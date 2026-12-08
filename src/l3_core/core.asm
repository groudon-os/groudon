// src/l3_core/core.asm — L3 Core: Jobs, Procs, Threads, Handles, VmObj, VmSpace, Futex, Job-Fair SMP Sched & GEX1 Loader
// Spec: docs/spec/01-architecture-and-objects.md, 03-memory-and-vmm.md, 04-arch-hal-traps-and-scheduling.md, 05-syscall-abi-ports-and-ipc.md, 11-gex-executable-format.md

import "std/atomic.asm" as atom
import "std/abi/gex.asm" as gex_abi
import "std/gex.asm" as sgex
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l1/cpu.asm" as cpu_hal
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/tlb.asm" as tlb
import "l1/uaccess.asm" as uacc
import "l1/lock.asm" as lck
import "l1/fpu.asm" as fpu_hal
import "l1/context.asm" as ctx_hal
import "l1/serial.asm" as serial
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm
import "l2/syspage.asm" as sysp
import "l2/port_ring_math.asm" as rmath

if_arch x86
    bits 64
    CORE_GEX_ARCH     = gex_abi.GEX_ARCH_X64
    CORE_TLB_VEC      = tt.VEC_TLB_SHOOTDOWN_X64
    CORE_RESCHED_VEC  = tt.VEC_RESCHED_X64
    CORE_PROCHALT_VEC = tt.VEC_PROC_HALT_X64
    CORE_USER_L4_END  = 256
    CORE_HUGE_MASK    = 0x80
    CORE_HUGE_VAL     = 0x80
elseif_arch aarch64
    CORE_GEX_ARCH     = gex_abi.GEX_ARCH_ARM64
    CORE_TLB_VEC      = tt.SGI_TLB_SHOOTDOWN_A64
    CORE_RESCHED_VEC  = tt.SGI_RESCHED_A64
    CORE_PROCHALT_VEC = tt.SGI_PROC_HALT_A64
    CORE_USER_L4_END  = 512
    CORE_HUGE_MASK    = 2
    CORE_HUGE_VAL     = 0
end

CORE_PT_ADDR_MASK  = 0x0000fffffffff000
VMO_MAX_PAGES      = 131072                 // 512 MiB max single VmObj (order-8 PA array = 1 MiB)
REAP_MAX_SPACES    = 16
REAP_MAX_VMOS      = 64

USER_PIC_BASE      = 0x0000000000400000
USER_STACK_TOP     = 0x0000000020000000
USER_DEFAULT_STACK = 262144
USER_NEXT_VA_INIT  = 0x0000000040000000
GEX_MAX_IMAGE_BYTES = 4194304               // 4 MiB (PMM order 10) max user GEX1 image size
CORE_MAX_CPUS      = 32
CONSOLE_STREAM_IDX = 1

// Kernel-private attached SPSC ring state (64B, parallel to ports_pool[MAX_PORTS])
struct PortRingState, layout=c
    attached:         u32                   // +0x00  0=copy mode, 1=mapped SPSC ring attached
    sq_busy:          u32                   // +0x04  1 while SQ doorbell is draining
    sq_owner_proc_id: u64                   // +0x08  monotonic ProcObj.id (immune to slot reuse!)
    sq_cap:           u16                   // +0x10  32
    sq_mask:          u16                   // +0x12  31
    cq_cap:           u16                   // +0x14  32
    cq_mask:          u16                   // +0x16  31
    sq_tail:          u32                   // +0x18  kernel shadow SQ tail
    seen_sq_head:     u32                   // +0x1C  last validated monotonic SQ user head
    cq_head:          u32                   // +0x20  kernel shadow CQ head
    seen_cq_tail:     u32                   // +0x24  last validated monotonic CQ user tail
    sq_vmo_idx:       u32                   // +0x28  pinned SQ VmObj index
    cq_vmo_idx:       u32                   // +0x2C  pinned CQ VmObj index
    sq_page0_va:      u64                   // +0x30  HHDM VA of SQ page 0
    cq_page0_va:      u64                   // +0x38  HHDM VA of CQ page 0
end
assert PortRingState.SIZE == 64

region bss, nobits, align=16
    core_lock:          reserve u8[lt.SpinLock.SIZE]
    ipc_lock:           reserve u8[lt.SpinLock.SIZE]
    futex_lock:         reserve u8[lt.SpinLock.SIZE]
    sched_lock:         reserve u8[lt.SpinLock.SIZE]
    core_tlb_lock:      reserve u8[lt.SpinLock.SIZE]
    core_tlb_busy:      reserve u64
    core_tlb_req:       reserve u8[lt.TlbShootdownReq.SIZE]

    core_online_cpus:   reserve u64
    core_next_id:       reserve u64
    core_kstack_slot:   reserve u64
    core_next_asid:     reserve u64
    core_sched_active:  reserve u32
    core_pid1_exit:     reserve u64
    dev_cb_ptr:         reserve u64
    dev_teardown_mask:  reserve u64
    dev_teardown_inprog: reserve u64
    core_reap_busy:     reserve u64
    reap_sp_idx:        reserve u32[REAP_MAX_SPACES]
    reap_sp_asid:       reserve u32[REAP_MAX_SPACES]
    reap_sp_root:       reserve u64[REAP_MAX_SPACES]
    reap_vm_idx:        reserve u32[REAP_MAX_VMOS]

    cpu_idle_tid:       reserve u32[CORE_MAX_CPUS]
    cpu_cur_tid:        reserve u32[CORE_MAX_CPUS]
    cpu_last_ts:        reserve u64[CORE_MAX_CPUS]
    cpu_sched_irq:      reserve u64[CORE_MAX_CPUS]

    jobs_pool:          reserve u8[st.MAX_JOBS * st.JobObj.SIZE]
    procs_pool:         reserve u8[st.MAX_PROCS * st.ProcObj.SIZE]
    threads_pool:       reserve u8[st.MAX_THREADS * st.ThreadObj.SIZE]
    align 16
    fpu_pool:           reserve u8[st.MAX_THREADS * st.FPU_STATE_BYTES]
    vmobjs_pool:        reserve u8[st.MAX_VMOBJS * st.VmObjRec.SIZE]
    vmspaces_pool:      reserve u8[st.MAX_VMSPACES * st.VmSpaceRec.SIZE]
    vmas_pool:          reserve u8[st.MAX_VMSPACES * st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE]
    handles_pool:       reserve u8[st.MAX_PROCS * st.MAX_HANDLES_PER_PROC * st.HandleEntry.SIZE]
    ports_pool:         reserve u8[ipc.MAX_PORTS * ipc.PortObj.SIZE]
    port_rings_pool:    reserve u8[ipc.MAX_PORTS * PortRingState.SIZE]
    binds_pool:         reserve u8[ipc.MAX_PORT_BINDS * ipc.PortBindRec.SIZE]
    timers_pool:        reserve u8[ipc.MAX_PORT_TIMERS * ipc.PortTimerRec.SIZE]
    chans_pool:         reserve u8[ipc.MAX_CHAN_PAIRS * 2 * ipc.ChanEndRec.SIZE]
    streams_pool:       reserve u8[ipc.MAX_STREAM_PAIRS * 2 * ipc.StreamEndRec.SIZE]

    // Scratch buffers protected by core_lock (never on 16 KiB kernel stack!)
    gex_policy_buf:     reserve u8[sgex.GexPolicy.SIZE]
    gex_info_buf:       reserve u8[sgex.GexInfo.SIZE]
    spawn_desc_buf:     reserve u8[st.ProcSpawnDesc.SIZE]
    spawn_grants_buf:   reserve u8[64 * st.HandleGrant.SIZE]
    stream_tmp_buf:     reserve u8[256]
    console_rx_buf:     reserve u8[256]
    console_rx_head:    reserve u32
    console_rx_tail:    reserve u32
end

region text
    // ---- Helper: core_ensure_pt_pages(arg0=min_needed, arg1=allow_reserve, cpu) -> ret0=OK or ERR_OOM ----
    align 4
    contract core_ensure_pt_pages
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_ensure_pt_pages:
        do
            let in_need @ abi.arg0, in_resv @ abi.arg1
            let need @ abi.s0, resv @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, align 16
                need = in_need
                resv = in_resv
                invoke vmm.vmm_pt_cache_count
                while r0 <u need do
                    a0 = 0
                    a1 := resv
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        r0 = err.ERR_OOM
                        goto .done
                    end
                    a0 := r0
                    invoke vmm.vmm_supply_pt_page
                    invoke vmm.vmm_pt_cache_count
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- Helper: core_tlb_shootdown_all(cpu) — global TLB shootdown across all online CPUs ----
    // MUST NOT be called while holding an IRQ-masked spinlock!
    align 4
    contract core_tlb_shootdown_all
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_tlb_shootdown_all:
        do
            let saved @ abi.s0, gen @ abi.s1, tbl @ abi.s2, ncpu @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // Pin calling thread to current CPU across entire shootdown protocol (IRQs stay enabled for IPIs!)
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 += 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32

                addr @t0, core_online_cpus
                ncpu = mem64[t0]
                if ncpu <=u 1 then
                    invoke tlb.tlb_flush_all
                    goto .done
                end

                // Acquire IRQ-enabled sender gate (never mask IRQs here so concurrent shootdown IPIs service cleanly!)
            .wait_gate:
                addr @a0, core_tlb_busy
                a1 = 1
                invoke atom.atomic_xchg_u64
                if r0 ~= 0 then
                    invoke atom.cpu_relax
                    goto .wait_gate
                end

                // Perform local flush on the exact pinned CPU that records self-ack & broadcasts IPI!
                invoke tlb.tlb_flush_all

                addr @a0, core_tlb_req
                invoke traps.traps_set_tlb_req

                addr @t0, core_tlb_req
                gen = mem64[t0 + lt.TlbShootdownReq.gen]
                gen += 1
                t1 = lt.TLB_OP_ALL
                mem64[t0 + lt.TlbShootdownReq.op] = t1
                t1 = 0
                mem64[t0 + lt.TlbShootdownReq.va] = t1
                mem64[t0 + lt.TlbShootdownReq.pages] = t1
                a0 = t0
                a0 += lt.TlbShootdownReq.gen
                a1 := gen
                invoke atom.atomic_store_rel_u64

                // Record own CPU ack
                mem64[cpu + tt.CpuLocal.tlb_gen] = gen

                // Broadcast TLB shootdown IPI to all other CPUs
                a0 = CORE_TLB_VEC
                invoke timer.timer_send_ipi_all_others

                // Wait for every online CPU to ack gen
                invoke cpu_hal.cpu_get_table
                tbl := r0
                i = 0
                while i <u ncpu do
                    a0 = i
                    a0 <<= 8
                    a0 += tbl
                    a0 += tt.CpuLocal.tlb_gen
                    invoke atom.atomic_load_acq_u64
                    if r0 <u gen then
                        invoke atom.cpu_relax
                    else
                        i += 1
                    end
                end

                addr @a0, core_tlb_busy
                a1 = 0
                invoke atom.atomic_store_rel_u64
            .done:
                t0:32 = mem32[cpu + tt.CpuLocal.preempt_count]
                t0:32 -= 1
                mem32[cpu + tt.CpuLocal.preempt_count] = t0:32
            end
            ret
        end

    // ---- core_init(arg0=online_cpus, cpu) — initialize all L3 object pools, idle threads & root Job ----
    align 4
    contract core_init
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_init:
        do
            let ncpu @ abi.s0, i @ abi.s1, p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ncpu = a0
                if ncpu == 0 then
                    ncpu = 1
                end
                if ncpu >u CORE_MAX_CPUS then
                    ncpu = CORE_MAX_CPUS
                end

                addr @a0, core_lock
                invoke lck.lock_init
                addr @a0, ipc_lock
                invoke lck.lock_init
                addr @a0, futex_lock
                invoke lck.lock_init
                addr @a0, sched_lock
                invoke lck.lock_init
                addr @a0, core_tlb_lock
                invoke lck.lock_init

                addr @t0, core_online_cpus
                mem64[t0] = ncpu

                // Seed core_tlb_req.gen strictly past any boot smp_stress tlb_gen so runtime shootdowns NEVER reuse boot acks!
                invoke cpu_hal.cpu_get_table
                p := r0
                i = 0
                a1 = 0
                while i <u ncpu do
                    t0 = i
                    t0 <<= 8
                    t0 += p
                    t1 = mem64[t0 + tt.CpuLocal.tlb_gen]
                    if t1 >u a1 then
                        a1 := t1
                    end
                    i += 1
                end
                addr @t0, core_tlb_req
                mem64[t0 + lt.TlbShootdownReq.gen] = a1

                addr @t0, core_next_id
                t1 = 1
                mem64[t0] = t1
                addr @t0, core_kstack_slot
                t1 = 32
                mem64[t0] = t1
                addr @t0, core_next_asid
                t1 = 1
                mem64[t0] = t1
                addr @t0, core_sched_active
                t1 = 0
                mem32[t0] = t1:32

                // Initialize Root Job (index 0): live physical RAM ceiling, weight=100, all CPUs permitted
                invoke pmm.pmm_get_total_pages
                t0 := r0
                t0 <<= typ.PAGE_SHIFT
                if t0 == 0 then
                    movi @t0, 0x0000000100000000
                end
                addr @p, jobs_pool
                mem64[p + st.JobObj.mem_limit] = t0
                t0 = 1
                mem64[p + st.JobObj.id] = t0
                t0 = -1
                mem32[p + st.JobObj.parent_idx] = t0:32
                t0 = 1
                mem32[p + st.JobObj.in_use] = t0:32
                t0 = 0
                mem64[p + st.JobObj.mem_committed] = t0
                t0 = st.BASE_WEIGHT
                mem32[p + st.JobObj.cpu_weight] = t0:32
                movi @t0, 0xffffffffffffffff
                mem64[p + st.JobObj.cpu_mask] = t0
                t0 = 1
                mem32[p + st.JobObj.ref_count] = t0:32

                // Initialize per-CPU idle threads (thread indices 0..ncpu-1)
                i = 0
                while i <u ncpu do
                    p = i
                    movi @t1, st.ThreadObj.SIZE
                    p *= t1
                    addr @t0, threads_pool
                    p += t0

                    t0 = i
                    t0 += 1
                    mem64[p + st.ThreadObj.id] = t0
                    t0 = 0
                    mem32[p + st.ThreadObj.proc_idx] = t0:32
                    mem32[p + st.ThreadObj.job_idx] = t0:32
                    t0 = st.THREAD_RUNNING
                    mem32[p + st.ThreadObj.state] = t0:32
                    mem32[p + st.ThreadObj.home_cpu] = i:32
                    t0 = 0
                    mem32[p + st.ThreadObj.is_user] = t0:32
                    t0 = 1
                    mem32[p + st.ThreadObj.in_use] = t0:32
                    mem32[p + st.ThreadObj.on_cpu] = t0:32

                    // Bind cpu_idle_tid[i] = i, cpu_cur_tid[i] = i
                    addr @t0, cpu_idle_tid
                    mem32[t0 + i * 4] = i:32
                    addr @t0, cpu_cur_tid
                    mem32[t0 + i * 4] = i:32

                    // Capture initial kstack_top from CpuLocal[i]
                    a0 := i
                    invoke cpu_hal.cpu_get_local
                    t0 = mem64[r0 + tt.CpuLocal.kstack_top]
                    mem64[p + st.ThreadObj.kstack_top] = t0

                    i += 1
                end
            end
            ret
        end

    // ---- Handle Table Primitives (caller holds core_lock or operates during init) ----
    // handle_slot_ptr(arg0=proc_idx, arg1=slot) -> ret0=&HandleEntry
    align 4
    contract handle_slot_ptr
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    handle_slot_ptr:
        do
            let pidx @ abi.arg0, slot @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            r0 := pidx
            r0 <<= 6                                    // * 64 slots
            r0 += slot
            r0 <<= 4                                    // * 16 bytes
            addr @t0, handles_pool
            r0 += t0
            ret
        end

    // core_handle_alloc_locked(arg0=proc_idx, arg1=obj_kind, arg2=obj_idx, arg3=rights) -> (ret0=handle, ret1=err)
    align 4
    contract core_handle_alloc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_handle_alloc_locked:
        do
            let pidx @ abi.arg0, kind @ abi.arg1, oidx @ abi.arg2, rights @ abi.arg3
            let slot @ abi.arg4, lim @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            slot = 0
            while slot <u st.MAX_HANDLES_PER_PROC do
                t0 = pidx
                t0 <<= 6
                t0 += slot
                t0 <<= 4
                addr @t1, handles_pool
                t0 += t1

                t1 = mem16[t0 + st.HandleEntry.obj_kind]
                if t1 == 0 then
                    t1:32 = mem32[t0 + st.HandleEntry.gen]
                    if t1:32 == 0 then
                        t1:32 = 1
                        mem32[t0 + st.HandleEntry.gen] = t1:32
                    end
                    movi @lim, 0xffffffff
                    if t1:32 <u lim:32 then
                        mem16[t0 + st.HandleEntry.obj_kind] = kind
                        mem16[t0 + st.HandleEntry.obj_idx] = oidx
                        mem32[t0 + st.HandleEntry.rights] = rights:32
                        r0 = t1
                        r0 <<= 16
                        r0 |= slot
                        r1 = err.OK
                        ret
                    end
                end
                slot += 1
            end
            r0 = 0
            r1 = err.ERR_QUOTA
            ret
        end

    // core_handle_alloc_at_locked(arg0=proc_idx, arg1=slot, arg2=obj_kind, arg3=obj_idx, arg4=rights) -> (ret0=handle, ret1=err)
    align 4
    contract core_handle_alloc_at_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_handle_alloc_at_locked:
        do
            let pidx @ abi.arg0, slot @ abi.arg1, kind @ abi.arg2, oidx @ abi.arg3, rights @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if slot >=u st.MAX_HANDLES_PER_PROC then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            t0 = pidx
            t0 <<= 6
            t0 += slot
            t0 <<= 4
            addr @t1, handles_pool
            t0 += t1

            t1:32 = mem32[t0 + st.HandleEntry.gen]
            if t1:32 == 0 then
                t1:32 = 1
                mem32[t0 + st.HandleEntry.gen] = t1:32
            end
            mem16[t0 + st.HandleEntry.obj_kind] = kind
            mem16[t0 + st.HandleEntry.obj_idx] = oidx
            mem32[t0 + st.HandleEntry.rights] = rights:32
            r0 = t1
            r0 <<= 16
            r0 |= slot
            r1 = err.OK
            ret
        end

    // core_handle_resolve_locked(arg0=proc_idx, arg1=handle, arg2=req_kind [0=any], arg3=req_rights) -> (ret0=obj_idx, ret1=err)
    // Also returns obj_kind in abi.arg2 if req_kind==0? No, keep ret0=obj_idx, ret1=err (or rights via inspect).
    align 4
    contract core_handle_resolve_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_handle_resolve_locked:
        do
            let pidx @ abi.arg0, h @ abi.arg1, rkind @ abi.arg2, rrights @ abi.arg3
            let ent @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if h == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            t0 = h
            t0 &= 0xffff                                // slot
            if t0 >=u st.MAX_HANDLES_PER_PROC then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            t1 = h
            t1 >>= 16                                   // expected gen
            if t1 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            ent = pidx
            ent <<= 6
            ent += t0
            ent <<= 4
            addr @t0, handles_pool
            ent += t0                                   // ent = *HandleEntry

            t0 = mem16[ent + st.HandleEntry.obj_kind]
            if t0 == 0 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            r0:32 = mem32[ent + st.HandleEntry.gen]
            if r0:32 ~= t1:32 then
                r0 = 0
                r1 = err.ERR_BAD_HANDLE
                ret
            end
            if rkind ~= 0 then
                if t0 ~= rkind then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    ret
                end
            end
            t0:32 = mem32[ent + st.HandleEntry.rights]
            t1 = t0
            t1 &= rrights
            if t1 ~= rrights then
                r0 = 0
                r1 = err.ERR_ACCESS
                ret
            end
            t0 = mem16[ent + st.HandleEntry.obj_idx]
            r0 = t0
            r1 = err.OK
            ret
        end

    // ---- Job Quota & Hierarchy Operations (caller holds core_lock) ----
    // core_job_charge_locked(arg0=job_idx, arg1=bytes) -> ret0=OK or ERR_QUOTA
    // Two-pass ancestor walk: checks EVERY ancestor before mutating ANY.
    align 4
    contract core_job_charge_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_job_charge_locked:
        do
            let jidx @ abi.arg0, bytes @ abi.arg1
            let cur @ abi.arg2, base @ abi.arg3, sum @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            addr @base, jobs_pool
            // Pass 1: verify all ancestors have headroom and are active
            cur := jidx
            while cur <u st.MAX_JOBS do
                t0 = cur
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                t0 += base
                t1:32 = mem32[t0 + st.JobObj.in_use]
                if t1:32 ~= 1 then
                    r0 = err.ERR_CANCELED
                    ret
                end
                t1 = mem64[t0 + st.JobObj.mem_committed]
                sum = t1
                sum += bytes
                if sum <u t1 then                        // overflow
                    r0 = err.ERR_QUOTA
                    ret
                end
                t1 = mem64[t0 + st.JobObj.mem_limit]
                if sum >u t1 then
                    r0 = err.ERR_QUOTA
                    ret
                end
                t1:32 = mem32[t0 + st.JobObj.parent_idx]
                cur = t1
            end

            // Pass 2: commit charge to all ancestors
            cur := jidx
            while cur <u st.MAX_JOBS do
                t0 = cur
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                t0 += base
                t1 = mem64[t0 + st.JobObj.mem_committed]
                t1 += bytes
                mem64[t0 + st.JobObj.mem_committed] = t1
                t1:32 = mem32[t0 + st.JobObj.parent_idx]
                cur = t1
            end
            r0 = err.OK
            ret
        end

    // core_job_uncharge_locked(arg0=job_idx, arg1=bytes)
    align 4
    contract core_job_uncharge_locked
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_job_uncharge_locked:
        do
            let cur @ abi.arg0, bytes @ abi.arg1, base @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            addr @base, jobs_pool
            while cur <u st.MAX_JOBS do
                t0 = cur
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                t0 += base
                t1 = mem64[t0 + st.JobObj.mem_committed]
                if t1 >=u bytes then
                    t1 -= bytes
                else
                    t1 = 0
                end
                mem64[t0 + st.JobObj.mem_committed] = t1
                t1:32 = mem32[t0 + st.JobObj.parent_idx]
                cur = t1
            end
            ret
        end

    // ---- Helper: core_vmo_pa_order(arg0=npages) -> ret0=buddy order (0..8) for pages_pa_va ----
    align 4
    contract core_vmo_pa_order
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_pa_order:
        do
            let in_np @ abi.arg0, ord @ abi.ret0, cap @ abi.t0, np @ abi.t1
            np := in_np
            ord = 0
            cap = 512
            while cap <u np do
                ord += 1
                cap <<= 1
            end
            ret
        end

    // ---- core_vmo_create_locked(arg0=job_idx, arg1=size_bytes, arg2=allow_reserve, cpu) -> (ret0=vmo_idx, ret1=err) ----
    // Dual-Gate Zero-Overcommit: Job ancestor quota + physical zeroed pages with 100% rollback on failure.
    align 4
    contract core_vmo_create_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_vmo_create_locked:
        do
            let in_jidx @ abi.arg0, in_sz @ abi.arg1, in_resv @ abi.arg2
            let jidx @ abi.s0, npages @ abi.s1, vidx @ abi.s2, arr_pa @ abi.s3, alloc_i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // Validate size: nonzero, page-aligned, <= 2048 pages (8 MiB: order-0/1/2 PA table)
            if in_sz == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_sz
            t0 &= typ.PAGE_OFFSET_MASK
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_sz
            t0 >>= typ.PAGE_SHIFT
            movi @t1, VMO_MAX_PAGES
            if t0 >u t1 then
                r0 = 0
                r1 = err.ERR_OOM
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(resv_s: u64), align 16
                jidx = in_jidx
                npages = t0
                mem64[stack + frame.resv_s] = in_resv
                alloc_i = 0

                // Find free VmObj slot
                vidx = 0
                while vidx <u st.MAX_VMOBJS do
                    t0 = vidx
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.VmObjRec.in_use]
                    if t1:32 == 0 then
                        goto .got_vslot
                    end
                    vidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_vslot:
                // Gate 1: Job-tree memory quota admission (backing bytes)
                a0 := jidx
                a1 = npages
                a1 <<= typ.PAGE_SHIFT
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                // Gate 2a: Allocate PA array (dynamic buddy order 0..8 -> up to 512 MiB VmObj)
                a0 := npages
                invoke core_vmo_pa_order
                if r0 ~= 0 then
                    a0 := r0
                    a1 = mem64[stack + frame.resv_s]
                    invoke pmm.pmm_alloc_order
                else
                    a0 = mem64[stack + frame.resv_s]
                    invoke pmm.pmm_alloc_zero_page
                end
                if r1 ~= err.OK then
                    a0 := jidx
                    a1 = npages
                    a1 <<= typ.PAGE_SHIFT
                    invoke core_job_uncharge_locked
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                arr_pa := r0

                // Gate 2b: Allocate & zero EVERY backing page upfront (zero overcommit!)
                while alloc_i <u npages do
                    a0 = 0                              // NEVER dip into kernel recovery reserve for VMO backing!
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        goto .rollback
                    end
                    movi @t0, typ.GROUDON_HHDM_BASE
                    t0 += arr_pa
                    mem64[t0 + alloc_i * 8] = r0
                    alloc_i += 1
                end

                // Publish VmObjRec
                t0 = vidx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.VmObjRec.id] = a1
                mem32[t0 + st.VmObjRec.owner_job_idx] = jidx:32
                a0 = mm.VMO_KIND_ANON
                mem16[t0 + st.VmObjRec.kind] = a0
                a0 = 0
                mem16[t0 + st.VmObjRec.flags] = a0
                a0 = npages
                a0 <<= typ.PAGE_SHIFT
                mem64[t0 + st.VmObjRec.size_bytes] = a0
                mem64[t0 + st.VmObjRec.page_count] = npages
                movi @a0, typ.GROUDON_HHDM_BASE
                a0 += arr_pa
                mem64[t0 + st.VmObjRec.pages_pa_va] = a0
                a0 = 0
                mem32[t0 + st.VmObjRec.map_count] = a0:32
                mem32[t0 + st.VmObjRec.write_maps] = a0:32
                a0 = 1
                mem32[t0 + st.VmObjRec.ref_count] = a0:32
                mem32[t0 + st.VmObjRec.in_use] = a0:32

                // Hold owning Job reference until VmObj is reaped & uncharged!
                t0 = jidx
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                addr @t1, jobs_pool
                t0 += t1
                a0:32 = mem32[t0 + st.JobObj.ref_count]
                a0:32 += 1
                mem32[t0 + st.JobObj.ref_count] = a0:32

                r0 := vidx
                r1 = err.OK
                goto .done

            .rollback:
                // Atomic rollback: free every already-allocated backing page + PA table + uncharge Job!
                while alloc_i ~= 0 do
                    alloc_i -= 1
                    movi @t0, typ.GROUDON_HHDM_BASE
                    t0 += arr_pa
                    a0 = mem64[t0 + alloc_i * 8]
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                a0 := npages
                invoke core_vmo_pa_order
                a1 := r0
                a0 := arr_pa
                invoke pmm.pmm_free_order
                a0 := jidx
                a1 = npages
                a1 <<= typ.PAGE_SHIFT
                invoke core_job_uncharge_locked
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // ---- core_vmo_write_bytes_locked(arg0=vmo_idx, arg1=vmo_off, arg2=src_va, arg3=len) ----
    // Copies kernel buffer into a VmObj's physical backing frames via HHDM (used for GEX loading / initrd).
    align 4
    contract core_vmo_write_bytes_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_write_bytes_locked:
        do
            let vidx @ abi.arg0, off @ abi.arg1, src @ abi.arg2, rem @ abi.arg3
            let arr @ abi.arg4, dst @ abi.arg5, t0 @ abi.t0, t1 @ abi.t1

            t0 = vidx
            t0 <<= 6
            addr @t1, vmobjs_pool
            t0 += t1
            arr = mem64[t0 + st.VmObjRec.pages_pa_va]

            while rem ~= 0 do
                t0 = off
                t0 >>= typ.PAGE_SHIFT
                dst = mem64[arr + t0 * 8]
                movi @t1, typ.GROUDON_HHDM_BASE
                dst += t1
                t1 = off
                t1 &= typ.PAGE_OFFSET_MASK
                dst += t1
                t0 = mem8[src]
                mem8[dst] = t0
                src += 1
                off += 1
                rem -= 1
            end
            ret
        end

    // ---- core_vmo_seal_exec_locked(arg0=vmo_idx, cpu) -> ret0=OK or ERR_BUSY/ERR_OOM ----
    // Downgrades HHDM alias of every backing page to RO+NX and runs ARM I-cache sync.
    // Caller must invoke core_tlb_shootdown_all AFTER releasing core_lock!
    align 4
    contract core_vmo_seal_exec_locked
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_vmo_seal_exec_locked:
        do
            let in_vidx @ abi.arg0
            let vrec @ abi.s0, arr @ abi.s1, npg @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vrec = in_vidx
                vrec <<= 6
                addr @t0, vmobjs_pool
                vrec += t0

                t0:32 = mem32[vrec + st.VmObjRec.write_maps]
                if t0:32 ~= 0 then
                    r0 = err.ERR_BUSY
                    goto .done
                end
                t0 = mem16[vrec + st.VmObjRec.flags]
                t1 = t0
                t1 &= mm.VMO_F_SEALED_EXEC
                if t1 ~= 0 then
                    r0 = err.OK
                    goto .done
                end

                arr = mem64[vrec + st.VmObjRec.pages_pa_va]
                npg = mem64[vrec + st.VmObjRec.page_count]
                i = 0
                while i <u npg do
                    // Ensure PT cache has >= 2 pages in case vmm_hhdm_set_ro splits a 2 MiB HHDM huge page!
                    a0 = 2
                    a1 = 1
                    invoke core_ensure_pt_pages
                    if r0 ~= err.OK then
                        goto .seal_rollback
                    end
                    a0 = mem64[arr + i * 8]
                    a1 = 1
                    invoke vmm.vmm_hhdm_set_ro
                    if r0 ~= err.OK then
                        goto .seal_rollback
                    end
                    movi @a0, typ.GROUDON_HHDM_BASE
                    t0 = mem64[arr + i * 8]
                    a0 += t0
                    a1 = typ.PAGE_SIZE
                    invoke fpu_hal.icache_sync_range
                    i += 1
                end

                t0 = mem16[vrec + st.VmObjRec.flags]
                t0 |= mm.VMO_F_SEALED_EXEC
                mem16[vrec + st.VmObjRec.flags] = t0
                r0 = err.OK
                goto .done

            .seal_rollback:
                // Roll back any already-sealed HHDM pages 0..i-1 so partial OOM never leaves orphaned RO pages!
                vrec := r0                              // save error code in vrec (dead after rollback)
                while i ~= 0 do
                    i -= 1
                    a0 = mem64[arr + i * 8]
                    a1 = 0
                    invoke vmm.vmm_hhdm_set_ro
                end
                r0 := vrec
            .done:
            end
            ret
        end

    // ---- core_vmspace_create_locked(arg0=job_idx, cpu) -> (ret0=space_idx, ret1=err) ----
    // Allocates user page-table root, clones upper half (x64), and maps GroudonSysPage RO+NX at SYSPAGE_VA!
    align 4
    contract core_vmspace_create_locked
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_vmspace_create_locked:
        do
            let in_jidx @ abi.arg0
            let jidx @ abi.s0, sidx @ abi.s1, root_pa @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                jidx = in_jidx
                sidx = 0
                while sidx <u st.MAX_VMSPACES do
                    t0 = sidx
                    t0 <<= 6
                    addr @t1, vmspaces_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.VmSpaceRec.in_use]
                    if t1:32 == 0 then
                        goto .got_sp
                    end
                    sidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_sp:
                a0 = 16
                a1 = 0
                invoke core_ensure_pt_pages
                if r0 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                root_pa := r0

                a0 := root_pa
                invoke vmm.vmm_create_user_root

                // Map read-only GroudonSysPage at SYSPAGE_VA (0x0000_7FFF_FFFF_0000)
                invoke sysp.syspage_get_pa
                if r0 ~= 0 then
                    a2 := r0
                    a0 := root_pa
                    movi @a1, typ.SYSPAGE_VA
                    a3 = mm.VM_PROT_READ
                    invoke vmm.vmm_map_user_page
                    if r0 ~= err.OK then
                        a0 := root_pa
                        a1 = 0
                        invoke pmm.pmm_free_order
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                end

                // Populate VmSpaceRec
                t0 = sidx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.VmSpaceRec.id] = a1
                mem64[t0 + st.VmSpaceRec.root_pa] = root_pa
                // Assign unique 1:1 slot ASID (1..MAX_VMSPACES) so live spaces NEVER collide on arm64!
                a1 = sidx
                a1 += 1
                mem32[t0 + st.VmSpaceRec.asid] = a1:32
                a0 = 0
                mem32[t0 + st.VmSpaceRec.vma_count] = a0:32
                a0 = 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a0
                movi @a0, USER_NEXT_VA_INIT
                mem64[t0 + st.VmSpaceRec.next_va] = a0
                mem32[t0 + st.VmSpaceRec.owner_job_idx] = jidx:32
                a0 = 1
                mem32[t0 + st.VmSpaceRec.ref_count] = a0:32
                mem32[t0 + st.VmSpaceRec.in_use] = a0:32

                // Hold owning Job reference until VmSpace is reaped!
                t0 = jidx
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                addr @t1, jobs_pool
                t0 += t1
                a0:32 = mem32[t0 + st.JobObj.ref_count]
                a0:32 += 1
                mem32[t0 + st.JobObj.ref_count] = a0:32

                r0 := sidx
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- core_vma_check_overlap_locked(arg0=space_idx, arg1=resv_start, arg2=resv_end) -> ret0=1 if overlap, 0 if clean ----
    align 4
    contract core_vma_check_overlap_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vma_check_overlap_locked:
        do
            let sidx @ abi.arg0, s_va @ abi.arg1, e_va @ abi.arg2
            let base @ abi.arg3, cnt @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = sidx
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            cnt:32 = mem32[t0 + st.VmSpaceRec.vma_count]

            base = sidx
            movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            base *= t1
            addr @t0, vmas_pool
            base += t0

            while cnt ~= 0 do
                t0 = mem64[base + st.VmaNode.resv_start]
                t1 = mem64[base + st.VmaNode.resv_end]
                if s_va <u t1 then
                    if e_va >u t0 then
                        r0 = 1
                        ret
                    end
                end
                base += st.VmaNode.SIZE
                cnt -= 1
            end
            r0 = 0
            ret
        end

    // ---- core_vm_map_locked(arg0=space_idx, arg1=hint_va, arg2=vmo_idx [0xFFFFFFFF=reserve], arg3=vmo_off, arg4=len, arg5=prot_and_flags, cpu) -> (ret0=usable_va, ret1=err) ----
    // prot_and_flags packs: low 32 bits = prot (VM_PROT_*), high 32 bits = map flags (VM_GUARD_*, VM_MAP_FIXED)
    align 4
    contract core_vm_map_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 400
        stack_net 0
    end
    core_vm_map_locked:
        do
            let in_sp @ abi.arg0, in_hint @ abi.arg1, in_vmo @ abi.arg2, in_off @ abi.arg3, in_len @ abi.arg4, in_pf @ abi.arg5
            let sidx @ abi.s0, u_va @ abi.s1, vidx @ abi.s2, u_len @ abi.s3, prot @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(vmo_off: u64, mflags: u64, resv_start: u64, resv_end: u64, root_pa: u64, mapped_i: u64, hint_s: u64), align 16

                sidx = in_sp
                vidx = in_vmo
                u_len = in_len
                mem64[stack + frame.hint_s] = in_hint
                mem64[stack + frame.vmo_off] = in_off
                prot = in_pf
                movi @t0, 0xffffffff
                prot &= t0
                t0 = in_pf
                t0 >>= 32
                mem64[stack + frame.mflags] = t0

                // Validate alignment & nonzero length
                if u_len == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 = u_len
                t0 |= in_hint
                t0 |= in_off
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                // Check VMA slot availability
                t0 = sidx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                if t1:32 >=u st.MAX_VMAS_PER_SPACE then
                    r0 = 0
                    r1 = err.ERR_QUOTA
                    goto .done
                end
                t1 = mem64[t0 + st.VmSpaceRec.root_pa]
                mem64[stack + frame.root_pa] = t1

                // If not reserve-only, validate strict W^X & VmObj bounds & sealed exec policy
                movi @t1, 0xffffffff
                if vidx ~= t1 then
                    t1 = prot
                    t1 &= mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
                    if t1 == mm.VM_PROT_WRITE | mm.VM_PROT_EXEC then
                        r0 = 0
                        r1 = err.ERR_INVAL
                        goto .done
                    end
                    if prot == 0 then
                        r0 = 0
                        r1 = err.ERR_INVAL
                        goto .done
                    end
                    t0 = vidx
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    a0 = mem64[t0 + st.VmObjRec.size_bytes]
                    a1 = mem64[stack + frame.vmo_off]
                    a1 += u_len
                    if a1 >u a0 then
                        r0 = 0
                        r1 = err.ERR_RANGE
                        goto .done
                    end
                    t1 = mem16[t0 + st.VmObjRec.flags]
                    a0 = prot
                    a0 &= mm.VM_PROT_EXEC
                    if a0 ~= 0 then
                        a1 = t1
                        a1 &= mm.VMO_F_SEALED_EXEC
                        if a1 == 0 then
                            r0 = 0
                            r1 = err.ERR_ACCESS
                            goto .done
                        end
                    end
                    a0 = prot
                    a0 &= mm.VM_PROT_WRITE
                    if a0 ~= 0 then
                        a1 = t1
                        a1 &= mm.VMO_F_SEALED_EXEC
                        if a1 ~= 0 then
                            r0 = 0
                            r1 = err.ERR_ACCESS
                            goto .done
                        end
                    end
                end

                // Compute usable VA + guard pages (VM_GUARD_LOW / VM_GUARD_HIGH)
                a0 = 0                                  // guard_lo
                a1 = 0                                  // guard_hi
                t0 = mem64[stack + frame.mflags]
                t1 = t0
                t1 &= mm.VM_GUARD_LOW
                if t1 ~= 0 then
                    a0 = typ.PAGE_SIZE
                end
                t1 = t0
                t1 &= mm.VM_GUARD_HIGH
                if t1 ~= 0 then
                    a1 = typ.PAGE_SIZE
                end

                t0 = mem64[stack + frame.hint_s]
                if t0 ~= 0 then
                    u_va := t0
                else
                    t0 = sidx
                    t0 <<= 6
                    addr @t1, vmspaces_pool
                    t0 += t1
                    u_va = mem64[t0 + st.VmSpaceRec.next_va]
                    u_va += a0                          // leave room for low guard
                end

                if u_va <u a0 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                t0 = u_va
                t0 -= a0
                mem64[stack + frame.resv_start] = t0
                t1 = u_va
                t1 += u_len
                t1 += a1
                mem64[stack + frame.resv_end] = t1

                // Bounds: [USER_NULL_GUARD_END, USER_SPACE_END)
                movi @a2, typ.USER_NULL_GUARD_END
                if t0 <u a2 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                movi @a2, typ.USER_SPACE_END
                if t1 >u a2 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end

                // Reject overlap with existing VMAs
                a0 := sidx
                a1 = mem64[stack + frame.resv_start]
                a2 = mem64[stack + frame.resv_end]
                invoke core_vma_check_overlap_locked
                if r0 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_EXISTS
                    goto .done
                end

                // If VmObj-backed, ensure PT cache headroom scaled to mapping length (rollback on OOM!)
                movi @t1, 0xffffffff
                if vidx ~= t1 then
                    a0 = u_len
                    a0 >>= 20
                    a0 += 16
                    a1 = 0
                    invoke core_ensure_pt_pages
                    if r0 ~= err.OK then
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end

                    t0 = 0
                    mem64[stack + frame.mapped_i] = t0
                    a2 = u_len
                    a2 >>= typ.PAGE_SHIFT
                    while t0 <u a2 do
                        // Look up page PA from VmObjRec.pages_pa_va[(vmo_off>>12) + i]
                        a0 = vidx
                        a0 <<= 6
                        addr @a1, vmobjs_pool
                        a0 += a1
                        a0 = mem64[a0 + st.VmObjRec.pages_pa_va]
                        a1 = mem64[stack + frame.vmo_off]
                        a1 >>= typ.PAGE_SHIFT
                        a1 += t0
                        a2 = mem64[a0 + a1 * 8]         // pa

                        a0 = mem64[stack + frame.root_pa]
                        a1 = t0
                        a1 <<= typ.PAGE_SHIFT
                        a1 += u_va                      // va
                        a3 := prot
                        invoke vmm.vmm_map_user_page
                        if r0 ~= err.OK then
                            // Rollback already-mapped pages
                            t0 = mem64[stack + frame.mapped_i]
                            while t0 ~= 0 do
                                t0 -= 1
                                mem64[stack + frame.mapped_i] = t0
                                a0 = mem64[stack + frame.root_pa]
                                a1 = t0
                                a1 <<= typ.PAGE_SHIFT
                                a1 += u_va
                                invoke vmm.vmm_unmap_user_page
                                t0 = mem64[stack + frame.mapped_i]
                            end
                            r0 = 0
                            r1 = err.ERR_OOM
                            goto .done
                        end
                        t0 = mem64[stack + frame.mapped_i]
                        t0 += 1
                        mem64[stack + frame.mapped_i] = t0
                        a2 = u_len
                        a2 >>= typ.PAGE_SHIFT
                    end

                    // Update VmObj ref_count, map_count & write_maps
                    t0 = vidx
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                    t1:32 = mem32[t0 + st.VmObjRec.map_count]
                    t1:32 += 1
                    mem32[t0 + st.VmObjRec.map_count] = t1:32
                    a0 = prot
                    a0 &= mm.VM_PROT_WRITE
                    if a0 ~= 0 then
                        t1:32 = mem32[t0 + st.VmObjRec.write_maps]
                        t1:32 += 1
                        mem32[t0 + st.VmObjRec.write_maps] = t1:32
                    end
                end

                // Append VmaNode to VmSpace
                t0 = sidx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                a0:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                a1 = a0
                a1 += 1
                mem32[t0 + st.VmSpaceRec.vma_count] = a1:32
                a1 = mem64[t0 + st.VmSpaceRec.map_gen]
                a1 += 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a1
                // Advance bump cursor past resv_end + 1 page cushion if unhinted
                a1 = mem64[stack + frame.hint_s]
                if a1 == 0 then
                    a1 = mem64[stack + frame.resv_end]
                    a2 = typ.PAGE_SIZE
                    a1 += a2
                    mem64[t0 + st.VmSpaceRec.next_va] = a1
                end

                t0 = sidx
                movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
                t0 *= t1
                addr @t1, vmas_pool
                t0 += t1
                movi @t1, st.VmaNode.SIZE
                a0 *= t1
                t0 += a0

                a1 = mem64[stack + frame.resv_start]
                mem64[t0 + st.VmaNode.resv_start] = a1
                a1 = mem64[stack + frame.resv_end]
                mem64[t0 + st.VmaNode.resv_end] = a1
                mem64[t0 + st.VmaNode.usable_start] = u_va
                a1 = u_va
                a1 += u_len
                mem64[t0 + st.VmaNode.usable_end] = a1
                mem32[t0 + st.VmaNode.vmo_idx] = vidx:32
                mem32[t0 + st.VmaNode.prot] = prot:32
                a1 = mem64[stack + frame.vmo_off]
                mem64[t0 + st.VmaNode.vmo_off] = a1

                r0 := u_va
                r1 = err.OK
            .done:
            end
            ret
        end

    // ---- core_vm_classify_fault_locked(arg0=space_idx, arg1=fault_addr, arg2=default_reason) -> ret0=classified_reason ----
    align 4
    contract core_vm_classify_fault_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vm_classify_fault_locked:
        do
            let sidx @ abi.arg0, faddr @ abi.arg1, def_r @ abi.arg2
            let base @ abi.arg3, cnt @ abi.arg4, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = sidx
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            cnt:32 = mem32[t0 + st.VmSpaceRec.vma_count]

            base = sidx
            movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            base *= t1
            addr @t0, vmas_pool
            base += t0

            while cnt ~= 0 do
                t0 = mem64[base + st.VmaNode.resv_start]
                t1 = mem64[base + st.VmaNode.resv_end]
                if faddr >=u t0 then
                    if faddr <u t1 then
                        // Inside VMA reserved span: check guard pages vs reserve-only!
                        t0 = mem64[base + st.VmaNode.usable_start]
                        t1 = mem64[base + st.VmaNode.usable_end]
                        if faddr <u t0 then
                            r0 = tt.FAULT_GUARD_PAGE
                            ret
                        end
                        if faddr >=u t1 then
                            r0 = tt.FAULT_GUARD_PAGE
                            ret
                        end
                        t0:32 = mem32[base + st.VmaNode.vmo_idx]
                        movi @t1, 0xffffffff
                        if t0:32 == t1:32 then
                            r0 = tt.FAULT_PAGE_UNCOMMITTED
                            ret
                        end
                        r0 := def_r
                        ret
                    end
                end
                base += st.VmaNode.SIZE
                cnt -= 1
            end
            r0 := def_r
            ret
        end

    // ---- core_vm_resolve_futex_locked(arg0=space_idx, arg1=user_va) -> (ret0=vmo_id [0=unmapped], ret1=obj_off) ----
    align 4
    contract core_vm_resolve_futex_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_vm_resolve_futex_locked:
        do
            let sidx @ abi.arg0, va @ abi.arg1
            let base @ abi.arg2, cnt @ abi.arg3, vi @ abi.arg4, off @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = sidx
            t0 <<= 6
            addr @t1, vmspaces_pool
            t0 += t1
            cnt:32 = mem32[t0 + st.VmSpaceRec.vma_count]

            base = sidx
            movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
            base *= t1
            addr @t0, vmas_pool
            base += t0

            while cnt ~= 0 do
                t0 = mem64[base + st.VmaNode.usable_start]
                t1 = mem64[base + st.VmaNode.usable_end]
                if va >=u t0 then
                    if va <u t1 then
                        vi:32 = mem32[base + st.VmaNode.vmo_idx]
                        movi @t1, 0xffffffff
                        if vi:32 == t1:32 then
                            r0 = 0
                            r1 = 0
                            ret
                        end
                        // Compute off first while base & va are untouched, then load vmo_id into r0!
                        off = mem64[base + st.VmaNode.vmo_off]
                        off += va
                        off -= t0
                        vi <<= 6
                        addr @t1, vmobjs_pool
                        vi += t1
                        r0 = mem64[vi + st.VmObjRec.id]
                        r1 := off
                        ret
                    end
                end
                base += st.VmaNode.SIZE
                cnt -= 1
            end
            r0 = 0
            r1 = 0
            ret
        end

    // ---- Scheduler Core: Job-Fair Preemptive SMP Selection & Context Switch ----
    // core_sched_finish_switch(arg0=saved_irq, cpu) — releases sched_lock with caller's OWN saved IRQ state
    align 4
    contract core_sched_finish_switch
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    core_sched_finish_switch:
        do
            let in_irq @ abi.arg0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            frame save abi.lr, align 16
                a1 := in_irq
                addr @a0, sched_lock
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release
            end
            ret
        end

    // core_user_thread_trampoline() — first execution frame for every new Ring-3/EL0 user thread
    align 4
if_arch x86
    contract core_user_thread_trampoline
        inputs    cpu
        outputs   none
        clobbers  rax, rbx, rcx, rdx, rsi, rdi, rbp, r8, r9, r10, r11, r12, r13, r14, r15, flags
        stack_max 192
        stack_net 0
        raw_entry
    end
elseif_arch aarch64
    contract core_user_thread_trampoline
        inputs    cpu
        outputs   none
        clobbers  x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15, x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30, flags
        stack_max 192
        stack_net 0
        raw_entry
    end
end
    core_user_thread_trampoline:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            // Release sched_lock held across sched_switch_ctx (IF=0 until enter_user_first iretq/eret!)
            a0 = 0
            invoke core_sched_finish_switch
            t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            addr @t1, cpu_cur_tid
            t0:32 = mem32[t1 + t0 * 4]
            movi @t1, st.ThreadObj.SIZE
            t0 *= t1
            addr @t1, threads_pool
            t0 += t1
            a0 = mem64[t0 + st.ThreadObj.user_pc]
            a1 = mem64[t0 + st.ThreadObj.user_sp]
            a2 = mem64[t0 + st.ThreadObj.user_arg0]
            a3 = mem64[t0 + st.ThreadObj.user_tls]
            if_arch x86
                jmp ctx_hal.enter_user_first
            elseif_arch aarch64
                b ctx_hal.enter_user_first
            end
        end

    // core_sched_resched(cpu) — bill elapsed Job CPU-ns, expire futex deadlines, pick Job-fair next thread & switch!
    // Matches cb_sched_tick_fn contract cleanly so traps.asm calls it directly via advise:contract!
    align 4
if_arch aarch64
    contract core_sched_resched
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 384
        stack_net 0
    end
elseif_arch x86
    contract core_sched_resched
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
end
    core_sched_resched:
        do
            let cid @ abi.s0, prev_tid @ abi.s1, next_tid @ abi.s2, now_ns @ abi.s3, best_jvr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(prev_ptr: u64, next_ptr: u64, best_tvr: u64, cpu_bit: u64, saved_irq: u64), align 16

                // Skip if scheduler not yet started (during M1/M3 early boot)
                addr @t0, core_sched_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    goto .done
                end

                invoke timer.timer_now_ns
                now_ns := r0

                // Expire any armed Port timers BEFORE taking sched_lock (strict lock order: 5 < 7!)
                a0 := now_ns
                invoke core_ipc_poll_timers

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.saved_irq] = r0
                cid:32 = mem32[cpu + tt.CpuLocal.cpu_id]

                t0 = 0
                mem32[cpu + tt.CpuLocal.need_resched] = t0:32

                // 1. Bill elapsed CPU-ns to outgoing thread & its Job (weighted vruntime!)
                addr @t0, cpu_cur_tid
                prev_tid:32 = mem32[t0 + cid * 4]
                a0 = prev_tid
                movi @t1, st.ThreadObj.SIZE
                a0 *= t1
                addr @t1, threads_pool
                a0 += t1
                mem64[stack + frame.prev_ptr] = a0

                addr @t0, cpu_last_ts
                t1 = mem64[t0 + cid * 8]
                mem64[t0 + cid * 8] = now_ns
                if t1 ~= 0 then
                    if now_ns >u t1 then
                        a1 = now_ns
                        a1 -= t1                        // delta_ns
                        t0:32 = mem32[a0 + st.ThreadObj.is_user]
                        if t0:32 ~= 0 then
                            t0 = mem64[a0 + st.ThreadObj.cpu_ns]
                            t0 += a1
                            mem64[a0 + st.ThreadObj.cpu_ns] = t0
                            t0 = mem64[a0 + st.ThreadObj.vruntime]
                            t0 += a1
                            mem64[a0 + st.ThreadObj.vruntime] = t0

                            t0:32 = mem32[a0 + st.ThreadObj.job_idx]
                            movi @t1, st.JobObj.SIZE
                            t0 *= t1
                            addr @t1, jobs_pool
                            t0 += t1
                            a2 = mem64[t0 + st.JobObj.cpu_ns_total]
                            a2 += a1
                            mem64[t0 + st.JobObj.cpu_ns_total] = a2

                            // job.vruntime += (delta_ns * BASE_WEIGHT) / job.cpu_weight
                            a2:32 = mem32[t0 + st.JobObj.cpu_weight]
                            if a2 == 0 then
                                a2 = st.BASE_WEIGHT
                            end
                            a3 = a1
                            movi @t1, st.BASE_WEIGHT
                            a3 *= t1
                            if_arch x86
                                mov rcx, @a2
                                mov rax, @a3
                                xor edx, edx
                                div rcx
                                mov @a3, rax
                            elseif_arch aarch64
                                udiv @a3, @a3, @a2
                            end
                            if a3 == 0 then
                                a3 = 1
                            end
                            a2 = mem64[t0 + st.JobObj.vruntime]
                            a2 += a3
                            mem64[t0 + st.JobObj.vruntime] = a2
                        end
                    end
                end

                // If outgoing thread was RUNNING (not BLOCKED/DEAD), make it RUNNABLE again
                t0:32 = mem32[a0 + st.ThreadObj.state]
                if t0:32 == st.THREAD_RUNNING then
                    t1:32 = mem32[a0 + st.ThreadObj.is_user]
                    if t1:32 ~= 0 then
                        t1 = st.THREAD_RUNNABLE
                        mem32[a0 + st.ThreadObj.state] = t1:32
                    end
                end

                // 2. Wake any blocked futex threads whose timeout deadline has expired
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        t1 = mem64[t0 + st.ThreadObj.wake_deadline]
                        if t1 ~= 0 then
                            if now_ns >=u t1 then
                                t1 = 0
                                mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                                t1 = err.ERR_TIMED_OUT
                                mem32[t0 + st.ThreadObj.futex_result] = t1:32
                                t1 = st.THREAD_RUNNABLE
                                mem32[t0 + st.ThreadObj.state] = t1:32
                            end
                        end
                    end
                    a0 += 1
                end

                // 3. Two-level Job-fair selection across runnable user threads eligible on `cid`
                if_arch x86
                    mov @t0, 1
                    mov rcx, @cid
                    shl @t0, cl
                elseif_arch aarch64
                    mov @t0, 1
                    lsl @t0, @t0, @cid
                end
                mem64[stack + frame.cpu_bit] = t0
                addr @t0, cpu_idle_tid
                next_tid:32 = mem32[t0 + cid * 4]
                movi @best_jvr, 0xffffffffffffffff
                mem64[stack + frame.best_tvr] = best_jvr

                // Once PID 1 (overseer) has terminated, select idle_tid so BSP exits core_bsp_run_until_pid1_exits promptly!
                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    a0 = st.MAX_THREADS                 // skip runnable scan -> stay on idle_tid!
                else
                    a0 = 0
                end
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 ~= st.THREAD_RUNNABLE then
                        goto .next_scan
                    end
                    t1:32 = mem32[t0 + st.ThreadObj.is_user]
                    if t1:32 == 0 then
                        goto .next_scan
                    end
                    // Never pick a thread still active on another CPU's stack!
                    if a0 ~= prev_tid then
                        t1:32 = mem32[t0 + st.ThreadObj.on_cpu]
                        if t1:32 ~= 0 then
                            goto .next_scan
                        end
                    end
                    // Check thread & job CPU affinity mask
                    a1 = mem64[t0 + st.ThreadObj.cpu_mask]
                    a2:32 = mem32[t0 + st.ThreadObj.job_idx]
                    movi @t1, st.JobObj.SIZE
                    a2 *= t1
                    addr @t1, jobs_pool
                    a2 += t1
                    t1 = mem64[a2 + st.JobObj.cpu_mask]
                    a1 &= t1
                    t1 = mem64[stack + frame.cpu_bit]
                    a1 &= t1
                    if a1 == 0 then
                        goto .next_scan
                    end
                    // Compare Job vruntime first, then intra-Job thread vruntime
                    a1 = mem64[a2 + st.JobObj.vruntime]
                    a3 = mem64[t0 + st.ThreadObj.vruntime]
                    if a1 <u best_jvr then
                        best_jvr := a1
                        mem64[stack + frame.best_tvr] = a3
                        next_tid := a0
                    elseif a1 == best_jvr then
                        t1 = mem64[stack + frame.best_tvr]
                        if a3 <u t1 then
                            mem64[stack + frame.best_tvr] = a3
                            next_tid := a0
                        end
                    end
                .next_scan:
                    a0 += 1
                end

                // Mark chosen next thread RUNNING and arm next preemption quantum (4 ms)
                a0 = next_tid
                movi @t1, st.ThreadObj.SIZE
                a0 *= t1
                addr @t1, threads_pool
                a0 += t1
                mem64[stack + frame.next_ptr] = a0
                t0 = st.THREAD_RUNNING
                mem32[a0 + st.ThreadObj.state] = t0:32
                mem32[a0 + st.ThreadObj.home_cpu] = cid:32
                addr @t0, cpu_cur_tid
                mem32[t0 + cid * 4] = next_tid:32

                movi @a0, st.QUANTUM_NS
                invoke timer.timer_arm_oneshot_ns

                // If same thread wins, just release sched_lock and return!
                if next_tid == prev_tid then
                    a0 = mem64[stack + frame.saved_irq]
                    invoke core_sched_finish_switch
                    goto .done
                end

                // 4. Mark prev off-CPU and next on-CPU under sched_lock (held across sched_switch_ctx!)
                a1 = mem64[stack + frame.prev_ptr]
                t0 = 0
                mem32[a1 + st.ThreadObj.on_cpu] = t0:32
                a2 = mem64[stack + frame.next_ptr]
                t0 = 1
                mem32[a2 + st.ThreadObj.on_cpu] = t0:32

                // Eager FPU save (prev) -> VmSpace root switch -> Eager FPU restore (next) -> sched_switch_ctx
                t0:32 = mem32[a1 + st.ThreadObj.is_user]
                if t0:32 ~= 0 then
                    a0 = mem64[a1 + st.ThreadObj.fpu_va]
                    invoke fpu_hal.fpu_save
                end

                a2 = mem64[stack + frame.next_ptr]
                t0:32 = mem32[a2 + st.ThreadObj.is_user]
                if t0:32 ~= 0 then
                    t0:32 = mem32[a2 + st.ThreadObj.proc_idx]
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    t0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                    t0 <<= 6
                    addr @t1, vmspaces_pool
                    t0 += t1
                    a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                    a1:32 = mem32[t0 + st.VmSpaceRec.asid]
                    invoke tlb.tlb_switch_user_root

                    a2 = mem64[stack + frame.next_ptr]
                    a0 = mem64[a2 + st.ThreadObj.fpu_va]
                    invoke fpu_hal.fpu_restore
                else
                    // Switching from user thread to kernel/idle: detach user CR3 / disable TTBR0 so VmSpace can quiesce!
                    a1 = mem64[stack + frame.prev_ptr]
                    t0:32 = mem32[a1 + st.ThreadObj.is_user]
                    if t0:32 ~= 0 then
                        invoke vmm.vmm_get_idle_root_pa
                        a0 := r0
                        a1 = 0
                        invoke tlb.tlb_switch_user_root
                    end
                end

                // Context switch with sched_lock HELD; resumed side / trampoline calls core_sched_finish_switch!
                a0 = mem64[stack + frame.prev_ptr]
                a0 += st.ThreadObj.saved_sp
                a2 = mem64[stack + frame.next_ptr]
                a1 = mem64[a2 + st.ThreadObj.saved_sp]
                a3 = mem64[a2 + st.ThreadObj.user_tls]
                a2 = mem64[a2 + st.ThreadObj.kstack_top]
                if_arch x86
                    call ctx_hal.sched_switch_ctx
                elseif_arch aarch64
                    stp x24, x25, [sp, -48]!
                    stp x26, x27, [sp, 16]
                    str x29, [sp, 32]
                    bl ctx_hal.sched_switch_ctx
                    ldr x29, [sp, 32]
                    ldp x26, x27, [sp, 16]
                    ldp x24, x25, [sp], 48
                end

                a0 = mem64[stack + frame.saved_irq]
                invoke core_sched_finish_switch
            .done:
            end
            ret
        end

    // ---- core_ap_sched_enter(cpu) — AP scheduler idle loop (verified cb_sched_tick_fn callback!) ----
    align 4
if_arch aarch64
    contract core_ap_sched_enter
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 448
        stack_net 0
    end
elseif_arch x86
    contract core_ap_sched_enter
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
end
    core_ap_sched_enter:
        do
            let t0 @ abi.t0, a0 @ abi.arg0
            frame save abi.lr, align 16
                invoke cpu_hal.irq_enable
                movi @a0, st.QUANTUM_NS
                invoke timer.timer_arm_oneshot_ns
            .ap_sched_loop:
                addr @t0, core_sched_active
                t0:32 = mem32[t0]
                if t0:32 == 0 then
                    goto .ap_sched_done
                end
                invoke core_sched_resched
                invoke cpu_hal.irq_enable
                invoke timer.timer_wait_irq
                goto .ap_sched_loop
            .ap_sched_done:
            end
            ret
        end

    // ---- core_bsp_run_until_pid1_exits(cpu) -> (ret0=pid1_state, ret1=pid1_exit_code) ----
    align 4
if_arch aarch64
    contract core_bsp_run_until_pid1_exits
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 576
        stack_net 0
    end
elseif_arch x86
    contract core_bsp_run_until_pid1_exits
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
end
    core_bsp_run_until_pid1_exits:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, core_sched_active
                t1 = 1
                mem32[t0] = t1:32

                invoke cpu_hal.irq_enable
                movi @a0, st.QUANTUM_NS
                invoke timer.timer_arm_oneshot_ns
                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

            .bsp_loop:
                // Check PID 1 (procs_pool[1]) state
                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    goto .pid1_done
                end
                invoke core_call_dev_poll
                invoke core_sched_resched
                // Re-check PID 1 & arm bounded 4 ms wakeup timer before hlt/wfi (zero lost-wakeup!)
                addr @t0, procs_pool
                t0 += st.ProcObj.SIZE
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_ALIVE then
                    goto .pid1_done
                end
                movi @a0, st.QUANTUM_NS
                invoke timer.timer_arm_oneshot_ns
                invoke cpu_hal.irq_enable
                invoke timer.timer_wait_irq
                goto .bsp_loop

            .pid1_done:
                // Stop scheduler and wake idle APs so they return cleanly to M3 idle loop
                addr @t0, core_sched_active
                r0 = 0
                mem32[t0] = r0:32
                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

                r0 := t1
                addr @t0, core_pid1_exit
                r1 = mem64[t0]
            end
            ret
        end

    // ---- core_cur_proc_idx(cpu) -> ret0=proc_idx of currently executing thread ----
    align 4
    contract core_cur_proc_idx
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_cur_proc_idx:
        do
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
            addr @t1, cpu_cur_tid
            t0:32 = mem32[t1 + t0 * 4]
            movi @t1, st.ThreadObj.SIZE
            t0 *= t1
            addr @t1, threads_pool
            t0 += t1
            r0:32 = mem32[t0 + st.ThreadObj.proc_idx]
            ret
        end

    // ---- core_handle_user_fault(arg0=reason, arg1=fault_addr, arg2=pc, arg3=sp, arg4=arch_code, cpu) ----
    // Matches cb_user_fault_fn! Latches first-writer-wins 64B FaultRecord, kills sibling threads, reschedules!
    align 4
if_arch aarch64
    contract core_handle_user_fault
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 512
        stack_net 0
    end
elseif_arch x86
    contract core_handle_user_fault
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
end
    core_handle_user_fault:
        do
            let in_r @ abi.arg0, in_fa @ abi.arg1, in_pc @ abi.arg2, in_sp @ abi.arg3, in_ac @ abi.arg4
            let reason @ abi.s0, faddr @ abi.s1, pidx @ abi.s2, tid @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pc_s: u64, sp_s: u64, ac_s: u64, ts_s: u64), align 16
                reason = in_r
                faddr = in_fa
                mem64[stack + frame.pc_s] = in_pc
                mem64[stack + frame.sp_s] = in_sp
                mem64[stack + frame.ac_s] = in_ac

                invoke timer.timer_now_ns
                mem64[stack + frame.ts_s] = r0

                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                tid:32 = mem32[t1 + t0 * 4]
                t0 = tid
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                pidx:32 = mem32[t0 + st.ThreadObj.proc_idx]

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                // Classify fault against VmSpace VMAs (detects FAULT_STACK_GUARD & FAULT_PAGE_UNCOMMITTED!)
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                a0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                a1 := faddr
                a2 := reason
                invoke core_vm_classify_fault_locked
                reason := r0

                // First-writer-wins atomic FaultRecord latch
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + st.ProcObj.fault_latched] = t1:32
                    a0 = t0
                    a0 += st.ProcObj.fault_rec
                    mem32[a0 + tt.FaultRecord.reason] = reason:32
                    t1 = 0
                    mem32[a0 + tt.FaultRecord.exit_status] = t1:32
                    mem64[a0 + tt.FaultRecord.fault_addr] = faddr
                    t1 = mem64[stack + frame.pc_s]
                    mem64[a0 + tt.FaultRecord.pc] = t1
                    t1 = mem64[stack + frame.sp_s]
                    mem64[a0 + tt.FaultRecord.sp] = t1
                    t1 = tid
                    movi @a1, st.ThreadObj.SIZE
                    t1 *= a1
                    addr @a1, threads_pool
                    t1 += a1
                    t1 = mem64[t1 + st.ThreadObj.id]
                    mem64[a0 + tt.FaultRecord.thread_id] = t1
                    t1 = mem64[stack + frame.ac_s]
                    mem64[a0 + tt.FaultRecord.arch_code] = t1
                    t1 = mem64[stack + frame.ts_s]
                    mem64[a0 + tt.FaultRecord.timestamp_ns] = t1
                    t1 = 0
                    mem64[a0 + tt.FaultRecord.reserved] = t1
                end

                t1 = st.PROC_FAULTED
                mem32[t0 + st.ProcObj.state] = t1:32

                // Mark all threads belonging to this process DEAD
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                        if t1:32 == pidx:32 then
                            t1 = st.THREAD_DEAD
                            mem32[t0 + st.ThreadObj.state] = t1:32
                        end
                    end
                    a0 += 1
                end

                a0 := pidx
                a1 = 1                                  // abrupt fault -> STREAM_ABORT on open streams
                invoke core_proc_close_all_handles_locked
                a0 = typ.OBJ_PROC
                a1 := pidx
                a2 = ipc.SIG_PROC_TERMINATED
                invoke core_ipc_notify_locked
                addr @t0, dev_teardown_mask
                a0 = 1
                if_arch x86
                    mov ecx, @pidx:32
                    shl @a0, cl
                elseif_arch aarch64
                    lsl @a0, @a0, @pidx
                end
                t1 = mem64[t0]
                t1 |= a0
                mem64[t0] = t1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                // Broadcast non-halting PROC_HALT IPI so running siblings drop off other CPUs
                a0 = CORE_PROCHALT_VEC
                invoke timer.timer_send_ipi_all_others

                // Reschedule away from this dead thread cleanly (never halts CPU!)
                invoke core_sched_resched
            end
            ret
        end

    // ---- core_thread_alloc_locked(arg0=proc_idx, arg1=pc, arg2=sp, arg3=arg0_val, arg4=tls, arg5=start_runnable, cpu) -> (ret0=tid, ret1=err) ----
    align 4
    contract core_thread_alloc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_thread_alloc_locked:
        do
            let in_pidx @ abi.arg0, in_pc @ abi.arg1, in_sp @ abi.arg2, in_uarg @ abi.arg3, in_tls @ abi.arg4, in_run @ abi.arg5
            let pidx @ abi.s0, tid @ abi.s1, kslot @ abi.s2, ktop @ abi.s3, jidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(pc_s: u64, sp_s: u64, ua_s: u64, tls_s: u64, run_s: u64, p0: u64, p1: u64, p2: u64, p3: u64), align 16
                pidx = in_pidx
                mem64[stack + frame.pc_s] = in_pc
                mem64[stack + frame.sp_s] = in_sp
                mem64[stack + frame.ua_s] = in_uarg
                mem64[stack + frame.tls_s] = in_tls
                mem64[stack + frame.run_s] = in_run

                // Find free ThreadObj slot (skip idle slots 0..online_cpus-1)
                addr @t0, core_online_cpus
                tid = mem64[t0]
                while tid <u st.MAX_THREADS do
                    t0 = tid
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 == 0 then
                        goto .got_t
                    end
                    tid += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .done

            .got_t:
                // Reuse permanently bound 16 KiB guarded kstack on recycled ThreadObj slot (0 shootdowns!)
                t0 = tid
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                ktop = mem64[t0 + st.ThreadObj.kstack_top]
                if ktop ~= 0 then
                    kslot:32 = mem32[t0 + st.ThreadObj.kstack_slot]
                    goto .have_kstack
                end

                // First-time slot use: allocate 4 physical pages + VM_GUARD_BOTH 16 KiB kernel stack!
                a0 = 8
                a1 = 1
                invoke core_ensure_pt_pages
                if r0 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = err.ERR_OOM
                    goto .done
                end
                mem64[stack + frame.p0] = r0
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    goto .err_p0
                end
                mem64[stack + frame.p1] = r0
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    goto .err_p1
                end
                mem64[stack + frame.p2] = r0
                a0 = 1
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    goto .err_p2
                end
                mem64[stack + frame.p3] = r0

                addr @t0, core_kstack_slot
                kslot = mem64[t0]
                t1 = kslot
                t1 += 1
                mem64[t0] = t1

                a0 := kslot
                a1 = mem64[stack + frame.p0]
                a2 = mem64[stack + frame.p1]
                a3 = mem64[stack + frame.p2]
                a4 = mem64[stack + frame.p3]
                invoke vmm.vmm_map_kstack_slot
                if r1 ~= err.OK then
                    goto .err_p3
                end
                ktop := r0

            .have_kstack:
                // Fetch owning Job index from ProcObj
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                jidx:32 = mem32[t0 + st.ProcObj.job_idx]

                // Initialize ThreadObj + FPU state + initial sched_switch_ctx frame
                t0 = tid
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1

                addr @a0, core_next_id
                a1 = mem64[a0]
                a1 += 1
                mem64[a0] = a1
                mem64[t0 + st.ThreadObj.id] = a1
                mem32[t0 + st.ThreadObj.proc_idx] = pidx:32
                mem32[t0 + st.ThreadObj.job_idx] = jidx:32
                mem32[t0 + st.ThreadObj.kstack_slot] = kslot:32
                mem64[t0 + st.ThreadObj.kstack_top] = ktop

                a0 := ktop
                addr @a1, core_user_thread_trampoline
                invoke ctx_hal.sched_prepare_kstack
                // Recompute t0 (clobbered by sched_prepare_kstack!)
                t0 = tid
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                mem64[t0 + st.ThreadObj.saved_sp] = r0

                a0 = mem64[stack + frame.pc_s]
                mem64[t0 + st.ThreadObj.user_pc] = a0
                a0 = mem64[stack + frame.sp_s]
                mem64[t0 + st.ThreadObj.user_sp] = a0
                a0 = mem64[stack + frame.ua_s]
                mem64[t0 + st.ThreadObj.user_arg0] = a0
                a0 = mem64[stack + frame.tls_s]
                mem64[t0 + st.ThreadObj.user_tls] = a0

                // Wire 16B-aligned FPU save buffer & initialize architectural default MXCSR/FCW
                a0 = tid
                movi @t1, st.FPU_STATE_BYTES
                a0 *= t1
                addr @a1, fpu_pool
                a0 += a1
                mem64[t0 + st.ThreadObj.fpu_va] = a0
                invoke fpu_hal.fpu_init_state

                // Recompute t0 (clobbered by fpu_init_state)
                t0 = tid
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1

                a0 = 0
                mem64[t0 + st.ThreadObj.vruntime] = a0
                mem64[t0 + st.ThreadObj.cpu_ns] = a0
                mem64[t0 + st.ThreadObj.wake_deadline] = a0
                mem64[t0 + st.ThreadObj.futex_vmo_id] = a0
                movi @a0, 0xffffffffffffffff
                mem64[t0 + st.ThreadObj.cpu_mask] = a0
                a0 = 1
                mem32[t0 + st.ThreadObj.is_user] = a0:32
                mem32[t0 + st.ThreadObj.in_use] = a0:32
                a0 = 0
                mem32[t0 + st.ThreadObj.on_cpu] = a0:32

                a0 = mem64[stack + frame.run_s]
                if a0 ~= 0 then
                    a0 = st.THREAD_RUNNABLE
                else
                    a0 = st.THREAD_BLOCKED
                end
                mem32[t0 + st.ThreadObj.state] = a0:32

                // Increment ProcObj.live_threads
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                a0:32 = mem32[t0 + st.ProcObj.live_threads]
                a0:32 += 1
                mem32[t0 + st.ProcObj.live_threads] = a0:32

                r0 := tid
                r1 = err.OK
                goto .done

            .err_p3:
                a0 = mem64[stack + frame.p3]
                a1 = 0
                invoke pmm.pmm_free_order
            .err_p2:
                a0 = mem64[stack + frame.p2]
                a1 = 0
                invoke pmm.pmm_free_order
            .err_p1:
                a0 = mem64[stack + frame.p1]
                a1 = 0
                invoke pmm.pmm_free_order
            .err_p0:
                a0 = mem64[stack + frame.p0]
                a1 = 0
                invoke pmm.pmm_free_order
                r0 = 0
                r1 = err.ERR_OOM
            .done:
            end
            ret
        end

    // ---- core_spawn_from_gex_buf(arg0=job_idx, arg1=gex_va, arg2=gex_len, arg3=entry_arg, arg4=stack_bytes, arg5=flags, cpu) -> (ret0=proc_idx, ret1=err) ----
    // Validates GEX_KIND_USER via std/gex.asm, creates VmSpace, maps RX/RO/RW segments (sealing RX!), maps VM_GUARD_BOTH stack, spawns main thread!
    align 4
    contract core_spawn_from_gex_buf
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1280
        stack_net 0
    end
    core_spawn_from_gex_buf:
        do
            let in_jidx @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2, in_earg @ abi.arg3, in_stk @ abi.arg4, in_flg @ abi.arg5
            let jidx @ abi.s0, gbuf @ abi.s1, sidx @ abi.s2, pidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(glen: u64, earg: u64, stk_sz: u64, sflags: u64, seg_i: u64, seg_cnt: u64, seg_ptr: u64, vmo_i: u64, entry_va: u64, stk_va: u64, need_tlb: u64), align 16
                jidx = in_jidx
                gbuf = in_buf
                mem64[stack + frame.glen] = in_len
                mem64[stack + frame.earg] = in_earg
                if in_stk == 0 then
                    movi @in_stk, USER_DEFAULT_STACK
                end
                // Align stack up to 4 KiB
                t0 = typ.PAGE_OFFSET_MASK
                in_stk += t0
                movi @t0, typ.PAGE_MASK
                in_stk &= t0
                mem64[stack + frame.stk_sz] = in_stk
                mem64[stack + frame.sflags] = in_flg
                t0 = 0
                mem64[stack + frame.need_tlb] = t0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                // 1. Validate GEX1 USER image via std/gex.asm (CRC32C + W^X + segment bounds + entry_rva)
                addr @a2, gex_policy_buf
                t0 = CORE_GEX_ARCH
                mem8[a2 + sgex.GexPolicy.expected_arch] = t0
                t0 = gex_abi.GEX_KIND_USER
                mem8[a2 + sgex.GexPolicy.expected_kind] = t0
                t0 = typ.PAGE_SHIFT
                mem8[a2 + sgex.GexPolicy.host_page_shift] = t0
                t0 = 0
                mem8[a2 + sgex.GexPolicy._pad0] = t0
                mem32[a2 + sgex.GexPolicy.flags] = t0:32
                mem64[a2 + sgex.GexPolicy.host_isa_mask] = t0

                a0 := gbuf
                a1 = mem64[stack + frame.glen]
                addr @a3, gex_info_buf
                invoke sgex.gex_validate
                if r0 ~= 0 then
                    r1 = err.ERR_INVAL
                    r0 = 0
                    goto .unlock_ret
                end

                addr @t0, gex_info_buf
                t1 = mem64[t0 + sgex.GexInfo.entry_rva]
                movi @a0, USER_PIC_BASE
                t1 += a0
                mem64[stack + frame.entry_va] = t1
                t1 = mem8[t0 + sgex.GexInfo.seg_count]
                mem64[stack + frame.seg_cnt] = t1

                // 2. Allocate free ProcObj slot (slot 1 = PID 1 overseer, 2..MAX_PROCS-1 = children)
                pidx = 1
                while pidx <u st.MAX_PROCS do
                    t0 = pidx
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 == st.PROC_UNUSED then
                        goto .got_proc
                    end
                    pidx += 1
                end
                r0 = 0
                r1 = err.ERR_QUOTA
                goto .unlock_ret

            .got_proc:
                // 3. Create VmSpace (with GroudonSysPage mapped RO+NX at SYSPAGE_VA)
                a0 := jidx
                invoke core_vmspace_create_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unlock_ret
                end
                sidx := r0

                // 4. Load & map every GEX1 segment strictly W^X (SEG_RX sealed via HHDM RO!)
                t0 = 0
                mem64[stack + frame.seg_i] = t0
                t1 = mem64[stack + frame.seg_cnt]
                while t0 <u t1 do
                    a0 := gbuf
                    a1 := t0
                    invoke sgex.gex_get_seg
                    mem64[stack + frame.seg_ptr] = r0

                    // Create zeroed VmObj of mem_size bytes (load from seg_ptr BEFORE setting a0 to avoid arm64 x0 alias!)
                    a1 = mem64[r0 + gex_abi.GexSegment.mem_size]
                    a0 := jidx
                    a2 = 0
                    invoke core_vmo_create_locked
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .unlock_ret
                    end
                    mem64[stack + frame.vmo_i] = r0

                    // Copy file_size bytes into VmObj (remainder stays zeroed for .bss!)
                    a2 = mem64[stack + frame.seg_ptr]
                    a3:32 = mem32[a2 + gex_abi.GexSegment.file_size]
                    if a3 ~= 0 then
                        a0 := r0
                        a1 = 0
                        t1 = mem64[a2 + gex_abi.GexSegment.file_off]
                        a2 = gbuf
                        a2 += t1
                        invoke core_vmo_write_bytes_locked
                    end

                    // Seal SEG_RX and choose strict W^X protection
                    a2 = mem64[stack + frame.seg_ptr]
                    t1 = mem8[a2 + gex_abi.GexSegment.kind]
                    if t1 == gex_abi.SEG_RX then
                        a0 = mem64[stack + frame.vmo_i]
                        invoke core_vmo_seal_exec_locked
                        if r0 ~= err.OK then
                            r1 := r0
                            r0 = 0
                            goto .unlock_ret
                        end
                        t0 = 1
                        mem64[stack + frame.need_tlb] = t0
                        a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
                    elseif t1 == gex_abi.SEG_RW then
                        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                    else
                        a5 = mm.VM_PROT_READ
                    end

                    a2 = mem64[stack + frame.seg_ptr]
                    a1 = mem64[a2 + gex_abi.GexSegment.vaddr_rva]
                    movi @t1, USER_PIC_BASE
                    a1 += t1
                    a4 = mem64[a2 + gex_abi.GexSegment.mem_size]
                    a0 := sidx
                    a2 = mem64[stack + frame.vmo_i]
                    a3 = 0
                    invoke core_vm_map_locked
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .unlock_ret
                    end
                    // Drop loader's transient VMO ref (VMA now holds the sole ref!)
                    t0 = mem64[stack + frame.vmo_i]
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + st.VmObjRec.ref_count] = t1:32
                    end

                    t0 = mem64[stack + frame.seg_i]
                    t0 += 1
                    mem64[stack + frame.seg_i] = t0
                    t1 = mem64[stack + frame.seg_cnt]
                end

                // 5. Allocate & map VM_GUARD_BOTH user stack!
                a0 := jidx
                a1 = mem64[stack + frame.stk_sz]
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unlock_ret
                end
                a2 := r0
                mem64[stack + frame.vmo_i] = r0
                movi @a1, USER_STACK_TOP
                a4 = mem64[stack + frame.stk_sz]
                a1 -= a4
                mem64[stack + frame.stk_va] = a1
                a0 := sidx
                a3 = 0
                movi @a5, mm.VM_PROT_READ | mm.VM_PROT_WRITE | (mm.VM_GUARD_BOTH << 32)
                invoke core_vm_map_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unlock_ret
                end
                // Drop loader's transient stack VMO ref (stack VMA now holds the sole ref!)
                t0 = mem64[stack + frame.vmo_i]
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end

                // 6. Populate ProcObj + default self handles (slot 0=Proc, slot 1=VmSpace, slot 2=Job)
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                mem64[t0 + st.ProcObj.id] = pidx
                mem32[t0 + st.ProcObj.job_idx] = jidx:32
                mem32[t0 + st.ProcObj.vmspace_idx] = sidx:32
                a0 = mem64[stack + frame.sflags]
                a0 &= st.SPAWN_SUSPENDED
                if a0 ~= 0 then
                    a1 = st.PROC_SUSPENDED
                else
                    a1 = st.PROC_ALIVE
                end
                mem32[t0 + st.ProcObj.state] = a1:32
                a1 = 0
                mem32[t0 + st.ProcObj.live_threads] = a1:32
                mem32[t0 + st.ProcObj.fault_latched] = a1:32
                mem32[t0 + st.ProcObj.pad0] = a1:32     // exec_reaped = 0
                a1 = 2                                  // 1 alive ref + 1 self Slot 0 handle!
                mem32[t0 + st.ProcObj.ref_count] = a1:32

                // Account self-handle refs for Slot 1 (VmSpace +1) and ProcObj + Slot 2 (Job +2)!
                t0 = sidx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                a1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                a1:32 += 1
                mem32[t0 + st.VmSpaceRec.ref_count] = a1:32

                t0 = jidx
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                addr @t1, jobs_pool
                t0 += t1
                a1:32 = mem32[t0 + st.JobObj.ref_count]
                a1:32 += 2
                mem32[t0 + st.JobObj.ref_count] = a1:32

                // Zero Proc handle table slots for this fresh process
                a0 = pidx
                a0 <<= 6
                a0 <<= 4
                addr @a1, handles_pool
                a0 += a1
                a1 = 0
                t1 = 0
                while a1 <u st.MAX_HANDLES_PER_PROC * st.HandleEntry.SIZE do
                    mem64[a0 + a1] = t1
                    a1 += 8
                end

                a0 := pidx
                a1 = 0
                a2 = typ.OBJ_PROC
                a3 := pidx
                movi @a4, typ.RIGHT_ALL
                invoke core_handle_alloc_at_locked

                a0 := pidx
                a1 = 1
                a2 = typ.OBJ_VMSPACE
                a3 := sidx
                movi @a4, typ.RIGHT_ALL
                invoke core_handle_alloc_at_locked

                a0 := pidx
                a1 = 2
                a2 = typ.OBJ_JOB
                a3 := jidx
                movi @a4, typ.RIGHT_ALL
                invoke core_handle_alloc_at_locked

                // 7. Create main user thread (initial SP = USER_STACK_TOP - 16, 16B aligned)
                a0 := pidx
                a1 = mem64[stack + frame.entry_va]
                movi @a2, USER_STACK_TOP
                a2 -= 16
                a3 = mem64[stack + frame.earg]
                a4 = 0
                a5 = mem64[stack + frame.sflags]
                a5 &= st.SPAWN_SUSPENDED
                if a5 == 0 then
                    a5 = 1
                else
                    a5 = 0
                end
                invoke core_thread_alloc_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .unlock_ret
                end
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                mem32[t0 + st.ProcObj.main_tid] = r0:32

                r0 := pidx
                r1 = err.OK

            .unlock_ret:
                // Save return tuple across unlock & optional global TLB shootdown
                pidx := r0
                sidx := r1
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.need_tlb]
                if t0 ~= 0 then
                    invoke core_tlb_shootdown_all
                end
                r0 := pidx
                r1 := sidx
            end
            ret
        end

    // ---- core_grant_pid1_boot_handles(arg0=child_gex_va, arg1=child_gex_len, arg2=initrd_va, arg3=initrd_len, cpu) -> ret0=OK or err ----
    // Pre-wires PID 1 (overseer) Slot 3 = sealed child GEX, Slot 4 = Console Stream, Slot 5 = RO initrd VmObj!
    align 4
    contract core_grant_pid1_boot_handles
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_grant_pid1_boot_handles:
        do
            let in_va @ abi.arg0, in_len @ abi.arg1, in_iva @ abi.arg2, in_ilen @ abi.arg3
            let gva @ abi.s0, glen @ abi.s1, saved @ abi.s2, res @ abi.s3, vidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(iva: u64, ilen: u64), align 16
                gva = in_va
                glen = in_len
                mem64[stack + frame.iva] = in_iva
                mem64[stack + frame.ilen] = in_ilen
                res = err.OK

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                // Slot 4: Full-Duplex Console ByteStream handle (OBJ_BYTE_STREAM, CONSOLE_STREAM_IDX)
                a0 = 1
                a1 = 4
                a2 = typ.OBJ_BYTE_STREAM
                a3 = CONSOLE_STREAM_IDX
                movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_DUP | typ.RIGHT_TRANSFER | typ.RIGHT_INSPECT
                invoke core_handle_alloc_at_locked

                // Slot 3: Sealed VmObj holding child GEX binary (if provided)
                if gva ~= 0 then
                    if glen ~= 0 then
                        a1 = glen
                        t0 = typ.PAGE_OFFSET_MASK
                        a1 += t0
                        movi @t0, typ.PAGE_MASK
                        a1 &= t0
                        a0 = 0                          // charge to Root Job
                        a2 = 0
                        invoke core_vmo_create_locked
                        if r1 ~= err.OK then
                            res := r1
                            goto .rel
                        end
                        vidx := r0
                        a0 := vidx
                        a1 = 0
                        a2 := gva
                        a3 := glen
                        invoke core_vmo_write_bytes_locked

                        // Store exact logical file length in VmObjRec.size_bytes? No, keep size_bytes page-aligned;
                        // gex_validate reads header.file_bytes directly! Wait: let's store exact length?
                        // std/gex.asm checks `file_bytes == len`! So let's pass header.file_bytes when spawning from VMO!
                        a0 := vidx
                        invoke core_vmo_seal_exec_locked
                        if r0 ~= err.OK then
                            res := r0
                            goto .rel
                        end

                        a0 = 1
                        a1 = 3
                        a2 = typ.OBJ_VMOBJ
                        a3 := vidx
                        movi @a4, typ.RIGHT_READ | typ.RIGHT_EXEC | typ.RIGHT_MAP | typ.RIGHT_DUP | typ.RIGHT_TRANSFER | typ.RIGHT_INSPECT
                        invoke core_handle_alloc_at_locked
                    end
                end

                // Slot 5: Read-Only VMO_KIND_FILE_RO holding full GRD1 initrd archive (for overseer catalog!)
                gva = mem64[stack + frame.iva]
                glen = mem64[stack + frame.ilen]
                if gva ~= 0 then
                    if glen ~= 0 then
                        a1 = glen
                        t0 = typ.PAGE_OFFSET_MASK
                        a1 += t0
                        movi @t0, typ.PAGE_MASK
                        a1 &= t0
                        a0 = 0
                        a2 = 0
                        invoke core_vmo_create_locked
                        if r1 == err.OK then
                            vidx := r0
                            a0 := vidx
                            a1 = 0
                            a2 := gva
                            a3 := glen
                            invoke core_vmo_write_bytes_locked
                            t0 = vidx
                            t0 <<= 6
                            addr @a0, vmobjs_pool
                            t0 += a0
                            a0 = mm.VMO_KIND_FILE_RO
                            mem16[t0 + st.VmObjRec.kind] = a0
                            a0 = 1
                            a1 = 5
                            a2 = typ.OBJ_VMOBJ
                            a3 := vidx
                            movi @a4, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                            invoke core_handle_alloc_at_locked
                        end
                    end
                end

            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                invoke core_tlb_shootdown_all
                r0 := res
            end
            ret
        end

    // ---- Syscall Service Entrypoints (called from L5 src/l5_sys/syscall.asm) ----

    // core_sys_handle_close(arg0=handle, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_handle_close
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_sys_handle_close:
        do
            let in_h @ abi.arg0
            let h @ abi.s0, pidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                h = in_h
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := h
                a2 = 0
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                t0 = h
                t0 &= 0xffff
                a0 := pidx
                a1 := t0
                invoke handle_slot_ptr
                a2 := r0                                // save *HandleEntry out of r0 (arm64 x0 alias!)
                a0 = mem16[a2 + st.HandleEntry.obj_kind]
                a1 = mem16[a2 + st.HandleEntry.obj_idx]
                t0 = 0
                mem16[a2 + st.HandleEntry.obj_kind] = t0
                t0:32 = mem32[a2 + st.HandleEntry.gen]
                movi @t1, 0xffffffff
                if t0:32 <u t1:32 then
                    t0:32 += 1
                    mem32[a2 + st.HandleEntry.gen] = t0:32
                end
                a2 = 0                                  // normal close
                invoke core_obj_ref_dec_locked
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_handle_dup(arg0=handle, arg1=rights_mask, cpu) -> (ret0=new_handle, ret1=err)
    align 4
    contract core_sys_handle_dup
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_sys_handle_dup:
        do
            let in_h @ abi.arg0, in_rm @ abi.arg1
            let h @ abi.s0, rmask @ abi.s1, pidx @ abi.s2, saved @ abi.s3, out_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                h = in_h
                rmask = in_rm
                out_h = 0
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := h
                a2 = 0
                a3 = typ.RIGHT_DUP
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    goto .rel
                end
                t0 = h
                t0 &= 0xffff
                a0 := pidx
                a1 := t0
                invoke handle_slot_ptr
                // Reject rights escalation (rmask must be subset of old rights -> ERR_INVAL per M5 error matrix!)
                t0:32 = mem32[r0 + st.HandleEntry.rights]
                t1 = rmask
                t1 &= t0
                if t1 ~= rmask then
                    r1 = err.ERR_INVAL
                    goto .rel
                end
                a1 = mem16[r0 + st.HandleEntry.obj_kind]
                a2 = mem16[r0 + st.HandleEntry.obj_idx]
                a0 := pidx
                a3 := rmask
                invoke core_handle_alloc_locked
                out_h := r0
                if r1 == err.OK then
                    t0 = h
                    t0 &= 0xffff
                    a0 := pidx
                    a1 := t0
                    invoke handle_slot_ptr
                    a2 := r0
                    a0 = mem16[a2 + st.HandleEntry.obj_kind]
                    a1 = mem16[a2 + st.HandleEntry.obj_idx]
                    invoke core_obj_ref_inc_locked
                    r1 = err.OK
                end
            .rel:
                h := r1
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_h
                r1 := h
            end
            ret
        end

    // core_sys_handle_inspect(arg0=handle, cpu) -> (ret0=kind|(rights<<16), ret1=err)
    align 4
    contract core_sys_handle_inspect
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_sys_handle_inspect:
        do
            let in_h @ abi.arg0
            let h @ abi.s0, pidx @ abi.s1, saved @ abi.s2, out_v @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                h = in_h
                out_v = 0
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := h
                a2 = 0
                a3 = typ.RIGHT_INSPECT
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                t0 = h
                t0 &= 0xffff
                a0 := pidx
                a1 := t0
                invoke handle_slot_ptr
                t0 = mem16[r0 + st.HandleEntry.obj_kind]
                t1:32 = mem32[r0 + st.HandleEntry.rights]
                t1 <<= 16
                out_v = t0
                out_v |= t1
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_v
                r1 := res
            end
            ret
        end

    // core_sys_job_create(arg0=parent_job_handle, cpu) -> (ret0=new_job_handle, ret1=err)
    align 4
    contract core_sys_job_create
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 544
        stack_net 0
    end
    core_sys_job_create:
        do
            let in_ph @ abi.arg0
            let ph @ abi.s0, pidx @ abi.s1, saved @ abi.s2, out_h @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ph = in_ph
                out_h = 0
                invoke core_drain_dev_teardowns
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ph
                a2 = typ.OBJ_JOB
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                a1 := r0                                // parent_job_idx

                // Find free JobObj slot
                a2 = 1
                while a2 <u st.MAX_JOBS do
                    t0 = a2
                    movi @t1, st.JobObj.SIZE
                    t0 *= t1
                    addr @t1, jobs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.JobObj.in_use]
                    if t1:32 == 0 then
                        goto .got_j
                    end
                    a2 += 1
                end
                res = err.ERR_QUOTA
                goto .rel

            .got_j:
                // Copy limits from parent job and initialize vruntime to parent's vruntime (no burst credit)
                a3 = a1
                movi @t1, st.JobObj.SIZE
                a3 *= t1
                addr @t1, jobs_pool
                a3 += t1                                // parent ptr

                addr @t1, core_next_id
                r0 = mem64[t1]
                r0 += 1
                mem64[t1] = r0
                mem64[t0 + st.JobObj.id] = r0
                mem32[t0 + st.JobObj.parent_idx] = a1:32
                t1 = 1
                mem32[t0 + st.JobObj.in_use] = t1:32
                t1 = mem64[a3 + st.JobObj.mem_limit]
                mem64[t0 + st.JobObj.mem_limit] = t1
                t1 = 0
                mem64[t0 + st.JobObj.mem_committed] = t1
                mem64[t0 + st.JobObj.cpu_ns_total] = t1
                t1:32 = mem32[a3 + st.JobObj.cpu_weight]
                mem32[t0 + st.JobObj.cpu_weight] = t1:32
                t1 = mem64[a3 + st.JobObj.cpu_mask]
                mem64[t0 + st.JobObj.cpu_mask] = t1
                t1 = mem64[a3 + st.JobObj.vruntime]
                mem64[t0 + st.JobObj.vruntime] = t1
                t1 = 1
                mem32[t0 + st.JobObj.ref_count] = t1:32

                // Child Job holds +1 reference on parent Job until child Job is reaped!
                t1:32 = mem32[a3 + st.JobObj.ref_count]
                t1:32 += 1
                mem32[a3 + st.JobObj.ref_count] = t1:32

                a0 := pidx
                a1 = typ.OBJ_JOB
                // a2 = new job_idx
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                res := r1

            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_h
                r1 := res
            end
            ret
        end

    // core_sys_job_set_quota(arg0=job_handle, arg1=quota_desc_user_va, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_job_set_quota
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_sys_job_set_quota:
        do
            let in_jh @ abi.arg0, in_uva @ abi.arg1
            let jh @ abi.s0, pidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(qbuf: u8[st.JobQuotaDesc.SIZE]), align 16
                jh = in_jh
                invoke core_cur_proc_idx
                pidx := r0

                // Copy JobQuotaDesc from user safely
                addr_stack @a0, frame.qbuf
                a1 := in_uva
                a2 = st.JobQuotaDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := jh
                a2 = typ.OBJ_JOB
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end

                t0 = r0
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                addr @t1, jobs_pool
                t0 += t1

                // Monotonic tightening against parent Job (if parent >= 0)
                addr_stack @a0, frame.qbuf
                a1 = mem64[a0 + st.JobQuotaDesc.flags]
                if a1 ~= 0 then
                    res = err.ERR_INVAL
                    goto .rel
                end

                a1 = mem64[a0 + st.JobQuotaDesc.mem_limit]
                if a1 ~= 0 then
                    a2:32 = mem32[t0 + st.JobObj.parent_idx]
                    if a2 <u st.MAX_JOBS then
                        movi @t1, st.JobObj.SIZE
                        a2 *= t1
                        addr @t1, jobs_pool
                        a2 += t1
                        t1 = mem64[a2 + st.JobObj.mem_limit]
                        if a1 >u t1 then
                            res = err.ERR_ACCESS
                            goto .rel
                        end
                    end
                    mem64[t0 + st.JobObj.mem_limit] = a1
                end

                a1:32 = mem32[a0 + st.JobQuotaDesc.cpu_weight]
                if a1:32 ~= 0 then
                    movi @t1, 10000
                    if a1:32 >u t1:32 then
                        res = err.ERR_INVAL
                        goto .rel
                    end
                    mem32[t0 + st.JobObj.cpu_weight] = a1:32
                end

                a1 = mem64[a0 + st.JobQuotaDesc.cpu_mask]
                if a1 ~= 0 then
                    mem64[t0 + st.JobObj.cpu_mask] = a1
                end
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_job_kill(arg0=job_handle, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_job_kill
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    core_sys_job_kill:
        do
            let in_jh @ abi.arg0
            let jh @ abi.s0, pidx @ abi.s1, saved @ abi.s2, jidx @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                jh = in_jh
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := jh
                a2 = typ.OBJ_JOB
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                jidx := r0

                // Compute recursive Job subtree bitmask (fixed-point over MAX_JOBS=32, zero recursion!)
                a2 = 1
                if_arch x86
                    mov ecx, @jidx:32
                    shl @a2, cl
                elseif_arch aarch64
                    lsl @a2, @a2, @jidx
                end
                a4 = 1
                while a4 ~= 0 do
                    a4 = 0
                    a0 = 1
                    while a0 <u st.MAX_JOBS do
                        t0 = a0
                        movi @t1, st.JobObj.SIZE
                        t0 *= t1
                        addr @t1, jobs_pool
                        t0 += t1
                        t1:32 = mem32[t0 + st.JobObj.in_use]
                        if t1:32 == 1 then
                            a1:32 = mem32[t0 + st.JobObj.parent_idx]
                            t1 = a2
                            if_arch x86
                                mov ecx, @a1:32
                                shr @t1, cl
                            elseif_arch aarch64
                                lsr @t1, @t1, @a1
                            end
                            t1 &= 1
                            if t1 ~= 0 then
                                t1 = 1
                                if_arch x86
                                    mov ecx, @a0:32
                                    shl @t1, cl
                                elseif_arch aarch64
                                    lsl @t1, @t1, @a0
                                end
                                a1 = a2
                                a1 &= t1
                                if a1 == 0 then
                                    a2 |= t1
                                    a4 = 1
                                end
                            end
                        end
                        a0 += 1
                    end
                end
                jidx := a2                              // jidx now holds killed_job_mask!

                // Mark every Job in killed_job_mask as killed (in_use=2)
                a0 = 1
                while a0 <u st.MAX_JOBS do
                    t1 = jidx
                    if_arch x86
                        mov ecx, @a0:32
                        shr @t1, cl
                    elseif_arch aarch64
                        lsr @t1, @t1, @a0
                    end
                    t1 &= 1
                    if t1 ~= 0 then
                        t0 = a0
                        movi @t1, st.JobObj.SIZE
                        t0 *= t1
                        addr @t1, jobs_pool
                        t0 += t1
                        t1 = 2
                        mem32[t0 + st.JobObj.in_use] = t1:32
                    end
                    a0 += 1
                end

                // Kill all procs & threads belonging to any Job in killed_job_mask (and close handles abruptly!)
                a0 = 1
                while a0 <u st.MAX_PROCS do
                    t0 = a0
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 == st.PROC_ALIVE then
                        a1:32 = mem32[t0 + st.ProcObj.job_idx]
                        t1 = jidx
                        if_arch x86
                            mov ecx, @a1:32
                            shr @t1, cl
                        elseif_arch aarch64
                            lsr @t1, @t1, @a1
                        end
                        t1 &= 1
                        if t1 ~= 0 then
                            t1 = st.PROC_FAULTED
                            mem32[t0 + st.ProcObj.state] = t1:32
                            addr @t0, dev_teardown_mask
                            t1 = 1
                            if_arch x86
                                mov ecx, @a0:32
                                shl @t1, cl
                            elseif_arch aarch64
                                lsl @t1, @t1, @a0
                            end
                            a1 = mem64[t0]
                            a1 |= t1
                            mem64[t0] = a1
                            a1 = 1
                            res := a0
                            invoke core_proc_close_all_handles_locked
                            a0 = typ.OBJ_PROC
                            a1 := res
                            a2 = ipc.SIG_PROC_TERMINATED
                            invoke core_ipc_notify_locked
                            a0 := res
                        end
                    end
                    a0 += 1
                end
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        a1:32 = mem32[t0 + st.ThreadObj.job_idx]
                        t1 = jidx
                        if_arch x86
                            mov ecx, @a1:32
                            shr @t1, cl
                        elseif_arch aarch64
                            lsr @t1, @t1, @a1
                        end
                        t1 &= 1
                        if t1 ~= 0 then
                            t1 = st.THREAD_DEAD
                            mem32[t0 + st.ThreadObj.state] = t1:32
                        end
                    end
                    a0 += 1
                end
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                if res == err.OK then
                    invoke core_drain_dev_teardowns
                end
                a0 = CORE_PROCHALT_VEC
                invoke timer.timer_send_ipi_all_others
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_vmo_create(arg0=job_handle, arg1=size_bytes, arg2=flags, cpu) -> (ret0=vmo_handle, ret1=err)
    align 4
    contract core_sys_vmo_create
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_sys_vmo_create:
        do
            let in_jh @ abi.arg0, in_sz @ abi.arg1, in_flg @ abi.arg2
            let jh @ abi.s0, sz @ abi.s1, pidx @ abi.s2, saved @ abi.s3, out_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                jh = in_jh
                sz = in_sz
                out_h = 0
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := jh
                a2 = typ.OBJ_JOB
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    goto .rel
                end

                a0 := r0
                a1 := sz
                a2 = 0                                  // NEVER use kernel recovery reserve!
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    goto .rel
                end

                a2 := r0
                a0 := pidx
                a1 = typ.OBJ_VMOBJ
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
            .rel:
                sz := r1
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_h
                r1 := sz
            end
            ret
        end

    // core_sys_vmo_seal_exec(arg0=vmo_handle, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_vmo_seal_exec
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_sys_vmo_seal_exec:
        do
            let in_vh @ abi.arg0
            let vh @ abi.s0, pidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vh = in_vh
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := vh
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                a0 := r0
                invoke core_vmo_seal_exec_locked
                res := r0
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                if res == err.OK then
                    invoke core_tlb_shootdown_all
                end
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_vm_reserve(arg0=space_h, arg1=hint_va, arg2=len, arg3=flags, cpu) -> (ret0=va, ret1=err)
    align 4
    contract core_sys_vm_reserve
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_sys_vm_reserve:
        do
            let in_sh @ abi.arg0, in_hint @ abi.arg1, in_len @ abi.arg2, in_flg @ abi.arg3
            let sh @ abi.s0, hint @ abi.s1, ulen @ abi.s2, flg @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sh = in_sh
                hint = in_hint
                ulen = in_len
                flg = in_flg
                invoke core_cur_proc_idx
                a5 := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := a5
                a1 := sh
                a2 = typ.OBJ_VMSPACE
                a3 = typ.RIGHT_MAP
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    r0 = 0
                    goto .rel
                end

                a0 := r0
                a1 := hint
                movi @a2, 0xffffffff                    // reserve-only VMA
                a3 = 0
                a4 := ulen
                a5 = flg
                a5 <<= 32
                invoke core_vm_map_locked
            .rel:
                hint := r0
                ulen := r1
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := hint
                r1 := ulen
            end
            ret
        end

    // core_sys_vm_commit(arg0=space_h, arg1=va, arg2=len, arg3=prot, cpu) -> (ret0=0, ret1=err)
    // Commits zero-overcommit anonymous pages into an existing reserve-only VMA at [va, va+len).
    align 4
    contract core_sys_vm_commit
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_sys_vm_commit:
        do
            let in_sh @ abi.arg0, in_va @ abi.arg1, in_len @ abi.arg2, in_prot @ abi.arg3
            let sidx @ abi.s0, uva @ abi.s1, ulen @ abi.s2, prot @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, vma_ptr: u64, vmo_i: u64, root_pa: u64, res_s: u64, map_i: u64, pidx_s: u64), align 16
                mem64[stack + frame.sh_s] = in_sh
                uva = in_va
                ulen = in_len
                prot = in_prot
                t0 = err.ERR_NOT_FOUND
                mem64[stack + frame.res_s] = t0

                // Validate W^X and alignment
                t0 = prot
                t0 &= mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
                if t0 == mm.VM_PROT_WRITE | mm.VM_PROT_EXEC then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                if ulen == 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                t0 = uva
                t0 |= ulen
                t0 &= typ.PAGE_OFFSET_MASK
                if t0 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                invoke core_cur_proc_idx
                mem64[stack + frame.pidx_s] = r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 = mem64[stack + frame.pidx_s]
                a1 = mem64[stack + frame.sh_s]
                a2 = typ.OBJ_VMSPACE
                a3 = typ.RIGHT_MAP
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_s] = r1
                    goto .rel
                end
                sidx := r0

                t0 = sidx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                mem64[stack + frame.root_pa] = a0
                a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                a2 = sidx
                movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
                a2 *= t1
                addr @t1, vmas_pool
                a2 += t1
                a3 = 0
                while a3 <u a1 do
                    t0 = a3
                    movi @t1, st.VmaNode.SIZE
                    t0 *= t1
                    t0 += a2
                    t1 = mem64[t0 + st.VmaNode.usable_start]
                    if t1 == uva then
                        t1 = mem64[t0 + st.VmaNode.usable_end]
                        t1 -= uva
                        if t1 == ulen then
                            a0:32 = mem32[t0 + st.VmaNode.vmo_idx]
                            movi @t1, 0xffffffff
                            if a0:32 == t1:32 then
                                mem64[stack + frame.vma_ptr] = t0
                                goto .do_commit
                            end
                        end
                    end
                    a3 += 1
                end
                goto .rel

            .do_commit:
                t0 = sidx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                a0:32 = mem32[t0 + st.VmSpaceRec.owner_job_idx]
                a1 := ulen
                a2 = 0
                invoke core_vmo_create_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res_s] = r1
                    goto .rel
                end
                mem64[stack + frame.vmo_i] = r0

                a0 = ulen
                a0 >>= 20
                a0 += 16
                a1 = 0
                invoke core_ensure_pt_pages
                if r0 ~= err.OK then
                    t0 = err.ERR_OOM
                    mem64[stack + frame.res_s] = t0
                    goto .rel
                end

                t0 = 0
                mem64[stack + frame.map_i] = t0
                t1 = ulen
                t1 >>= typ.PAGE_SHIFT
                while t0 <u t1 do
                    a0 = mem64[stack + frame.vmo_i]
                    a0 <<= 6
                    addr @a1, vmobjs_pool
                    a0 += a1
                    a0 = mem64[a0 + st.VmObjRec.pages_pa_va]
                    a2 = mem64[a0 + t0 * 8]
                    a0 = mem64[stack + frame.root_pa]
                    a1 = t0
                    a1 <<= typ.PAGE_SHIFT
                    a1 += uva
                    a3 := prot
                    invoke vmm.vmm_map_user_page
                    if r0 ~= err.OK then
                        t0 = err.ERR_OOM
                        mem64[stack + frame.res_s] = t0
                        goto .rel
                    end
                    t0 = mem64[stack + frame.map_i]
                    t0 += 1
                    mem64[stack + frame.map_i] = t0
                    t1 = ulen
                    t1 >>= typ.PAGE_SHIFT
                end

                t0 = mem64[stack + frame.vma_ptr]
                a0 = mem64[stack + frame.vmo_i]
                mem32[t0 + st.VmaNode.vmo_idx] = a0:32
                mem32[t0 + st.VmaNode.prot] = prot:32
                t0 = err.OK
                mem64[stack + frame.res_s] = t0
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 = 0
                r1 = mem64[stack + frame.res_s]
            .done:
            end
            ret
        end

    // core_sys_vm_map(arg0=space_h, arg1=hint_va, arg2=vmo_h, arg3=vmo_off, arg4=len, arg5=prot|(flags<<32), cpu) -> (ret0=va, ret1=err)
    align 4
    contract core_sys_vm_map
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_sys_vm_map:
        do
            let in_sh @ abi.arg0, in_hint @ abi.arg1, in_vh @ abi.arg2, in_off @ abi.arg3, in_len @ abi.arg4, in_pf @ abi.arg5
            let pidx @ abi.s0, sidx @ abi.s1, vidx @ abi.s2, saved @ abi.s3, out_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, hint_s: u64, vh_s: u64, off_s: u64, len_s: u64, pf_s: u64), align 16
                mem64[stack + frame.sh_s] = in_sh
                mem64[stack + frame.hint_s] = in_hint
                mem64[stack + frame.vh_s] = in_vh
                mem64[stack + frame.off_s] = in_off
                mem64[stack + frame.len_s] = in_len
                mem64[stack + frame.pf_s] = in_pf
                out_va = 0

                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 = mem64[stack + frame.sh_s]
                a2 = typ.OBJ_VMSPACE
                a3 = typ.RIGHT_MAP
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    goto .rel
                end
                sidx := r0

                a0 := pidx
                a1 = mem64[stack + frame.vh_s]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_MAP
                a4 = mem64[stack + frame.pf_s]
                a4 &= mm.VM_PROT_WRITE
                if a4 ~= 0 then
                    a3 |= typ.RIGHT_WRITE
                end
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    goto .rel
                end
                vidx := r0
                // Enforce VMO_KIND_FILE_RO immutability (never writable!)
                a4 = mem64[stack + frame.pf_s]
                a4 &= mm.VM_PROT_WRITE
                if a4 ~= 0 then
                    a4 = vidx
                    a4 <<= 6
                    addr @a5, vmobjs_pool
                    a4 += a5
                    a5 = mem16[a4 + st.VmObjRec.kind]
                    if a5 == mm.VMO_KIND_FILE_RO then
                        r1 = err.ERR_ACCESS
                        goto .rel
                    end
                end

                a0 := sidx
                a1 = mem64[stack + frame.hint_s]
                a2 := vidx
                a3 = mem64[stack + frame.off_s]
                a4 = mem64[stack + frame.len_s]
                a5 = mem64[stack + frame.pf_s]
                invoke core_vm_map_locked
                out_va := r0
            .rel:
                sidx := r1
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_va
                r1 := sidx
            end
            ret
        end

    // core_sys_vm_unmap(arg0=space_h, arg1=va, arg2=len, cpu) -> (ret0=0, ret1=err)
    // Unmaps VMA pages, cancels futex waiters on that mapping with ERR_FAULT, and shoots down TLBs across SMP!
    align 4
    contract core_sys_vm_unmap
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_sys_vm_unmap:
        do
            let in_sh @ abi.arg0, in_va @ abi.arg1, in_len @ abi.arg2
            let sh @ abi.s0, uva @ abi.s1, ulen @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sidx: u64, root_pa: u64, sp_id: u64, vmo_id: u64, pidx_s: u64), align 16
                sh = in_sh
                uva = in_va
                ulen = in_len
                res = err.ERR_NOT_FOUND
                invoke core_cur_proc_idx
                mem64[stack + frame.pidx_s] = r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 = mem64[stack + frame.pidx_s]
                a1 := sh
                a2 = typ.OBJ_VMSPACE
                a3 = typ.RIGHT_MAP
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                mem64[stack + frame.sidx] = r0

                t0 = r0
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                mem64[stack + frame.root_pa] = a0
                a0 = mem64[t0 + st.VmSpaceRec.id]
                mem64[stack + frame.sp_id] = a0

                // Find VMA starting at uva
                a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                a2 = mem64[stack + frame.sidx]
                movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
                a2 *= t1
                addr @t1, vmas_pool
                a2 += t1
                a3 = 0
                while a3 <u a1 do
                    t0 = a3
                    movi @t1, st.VmaNode.SIZE
                    t0 *= t1
                    t0 += a2
                    t1 = mem64[t0 + st.VmaNode.usable_start]
                    if t1 == uva then
                        goto .found_vma
                    end
                    a3 += 1
                end
                goto .rel

            .found_vma:
                // Save VmObj ID & decrement map_count / write_maps
                a1 = 0
                mem64[stack + frame.vmo_id] = a1
                a0:32 = mem32[t0 + st.VmaNode.vmo_idx]
                movi @t1, 0xffffffff
                if a0:32 ~= t1:32 then
                    t1 = a0
                    t1 <<= 6
                    addr @a2, vmobjs_pool
                    t1 += a2
                    a2 = mem64[t1 + st.VmObjRec.id]
                    mem64[stack + frame.vmo_id] = a2
                    a2:32 = mem32[t1 + st.VmObjRec.map_count]
                    if a2:32 ~= 0 then
                        a2:32 -= 1
                        mem32[t1 + st.VmObjRec.map_count] = a2:32
                    end
                    a2:32 = mem32[t1 + st.VmObjRec.ref_count]
                    if a2:32 ~= 0 then
                        a2:32 -= 1
                        mem32[t1 + st.VmObjRec.ref_count] = a2:32
                    end
                    a2:32 = mem32[t0 + st.VmaNode.prot]
                    a2 &= mm.VM_PROT_WRITE
                    if a2 ~= 0 then
                        a2:32 = mem32[t1 + st.VmObjRec.write_maps]
                        if a2:32 ~= 0 then
                            a2:32 -= 1
                            mem32[t1 + st.VmObjRec.write_maps] = a2:32
                        end
                    end
                end

                // Unmap every page in [usable_start, usable_end) using callee-saved uva/ulen
                uva = mem64[t0 + st.VmaNode.usable_start]
                ulen = mem64[t0 + st.VmaNode.usable_end]
                sh = a3                                 // save VMA slot idx
                while uva <u ulen do
                    a0 = mem64[stack + frame.root_pa]
                    a1 := uva
                    invoke vmm.vmm_unmap_user_page
                    t1 = typ.PAGE_SIZE
                    uva += t1
                end

                // Remove VMA by swapping last entry into slot `sh` & bump map_gen
                t0 = mem64[stack + frame.sidx]
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                a1:32 -= 1
                mem32[t0 + st.VmSpaceRec.vma_count] = a1:32
                a2 = mem64[t0 + st.VmSpaceRec.map_gen]
                a2 += 1
                mem64[t0 + st.VmSpaceRec.map_gen] = a2

                if sh <u a1 then
                    a2 = mem64[stack + frame.sidx]
                    movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
                    a2 *= t1
                    addr @t1, vmas_pool
                    a2 += t1
                    t0 = sh
                    movi @t1, st.VmaNode.SIZE
                    t0 *= t1
                    t0 += a2                            // dst
                    t1 = a1
                    movi @a0, st.VmaNode.SIZE
                    t1 *= a0
                    t1 += a2                            // src
                    a0 = 0
                    while a0 <u st.VmaNode.SIZE do
                        a3 = mem64[t1 + a0]
                        mem64[t0 + a0] = a3
                        a0 += 8
                    end
                end

                // Cancel any futex waiters parked in this VmSpace on this VmObj with ERR_FAULT!
                a1 = mem64[stack + frame.vmo_id]
                if a1 ~= 0 then
                    addr @a0, futex_lock
                    a1 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_take
                    a3 := r0
                    a0 = 0
                    while a0 <u st.MAX_THREADS do
                        t0 = a0
                        movi @t1, st.ThreadObj.SIZE
                        t0 *= t1
                        addr @t1, threads_pool
                        t0 += t1
                        t1:32 = mem32[t0 + st.ThreadObj.state]
                        if t1:32 == st.THREAD_BLOCKED then
                            t1 = mem64[t0 + st.ThreadObj.futex_space_id]
                            a2 = mem64[stack + frame.sp_id]
                            if t1 == a2 then
                                t1 = mem64[t0 + st.ThreadObj.futex_vmo_id]
                                a2 = mem64[stack + frame.vmo_id]
                                if t1 == a2 then
                                    t1 = 0
                                    mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                    mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                    t1 = err.ERR_FAULT
                                    mem32[t0 + st.ThreadObj.futex_result] = t1:32
                                    t1 = st.THREAD_RUNNABLE
                                    mem32[t0 + st.ThreadObj.state] = t1:32
                                end
                            end
                        end
                        a0 += 1
                    end
                    addr @a0, futex_lock
                    a1 := a3
                    a2 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_release
                end

                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                if res == err.OK then
                    invoke core_tlb_shootdown_all
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_proc_spawn(arg0=job_h, arg1=img_vmo_h, arg2=desc_user_va, cpu) -> (ret0=proc_h, ret1=err)
    align 4
    contract core_sys_proc_spawn
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1408
        stack_net 0
    end
    core_sys_proc_spawn:
        do
            let in_jh @ abi.arg0, in_vh @ abi.arg1, in_desc @ abi.arg2
            let caller_p @ abi.s0, jidx @ abi.s1, vidx @ abi.s2, child_p @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(jh_s: u64, vh_s: u64, desc_va: u64, gbuf_va: u64, gbuf_len: u64, gbuf_ord: u64, out_h: u64, grants_n: u64, err_s: u64), align 16
                mem64[stack + frame.jh_s] = in_jh
                mem64[stack + frame.vh_s] = in_vh
                mem64[stack + frame.desc_va] = in_desc
                t0 = 0
                mem64[stack + frame.out_h] = t0
                mem64[stack + frame.grants_n] = t0

                // Reclaim any dead Procs/Threads/VmSpaces/VmObjs before checking pool quota!
                invoke core_drain_dev_teardowns

                invoke core_cur_proc_idx
                caller_p := r0

                // Snapshot ProcSpawnDesc (64 bytes) and HandleGrant[] (<= 64) from user before taking locks!
                addr @a0, spawn_desc_buf
                a1 = mem64[stack + frame.desc_va]
                a2 = st.ProcSpawnDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                addr @t0, spawn_desc_buf
                t1:32 = mem32[t0 + st.ProcSpawnDesc.grants_len]
                if t1:32 >u 64 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                mem64[stack + frame.grants_n] = t1
                if t1 ~= 0 then
                    addr @a0, spawn_grants_buf
                    a1 = mem64[t0 + st.ProcSpawnDesc.grants_ptr]
                    a2 = t1
                    movi @t1, st.HandleGrant.SIZE
                    a2 *= t1
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                end

                // Resolve Job + sealed image VmObj & assemble contiguous kernel view for std/gex.asm
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := caller_p
                a1 = mem64[stack + frame.jh_s]
                a2 = typ.OBJ_JOB
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unlock_fail
                end
                jidx := r0

                a0 := caller_p
                a1 = mem64[stack + frame.vh_s]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_READ | typ.RIGHT_EXEC
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unlock_fail
                end
                vidx := r0

                // Verify VmObj is sealed for execution!
                t0 = vidx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                t1 = mem16[t0 + st.VmObjRec.flags]
                t1 &= mm.VMO_F_SEALED_EXEC
                if t1 == 0 then
                    a0 = err.ERR_ACCESS
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end

                // Read logical GEX file_bytes from header page 0 (+0x30) and copy into contiguous temp buddy block
                a0 = mem64[t0 + st.VmObjRec.pages_pa_va]
                a1 = mem64[a0 + 0]
                movi @t1, typ.GROUDON_HHDM_BASE
                a1 += t1
                a2 = mem64[a1 + gex_abi.GexHeader.file_bytes]
                a3 = mem64[t0 + st.VmObjRec.size_bytes]
                if a2 <u 64 then
                    a0 = err.ERR_INVAL
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                movi @t1, GEX_MAX_IMAGE_BYTES           // 4 MiB (order 10) cap on contiguous GEX1 image buffer
                if a2 >u t1 then
                    a0 = err.ERR_RANGE
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                if a2 >u a3 then
                    a0 = err.ERR_INVAL
                    mem64[stack + frame.err_s] = a0
                    goto .unlock_fail
                end
                mem64[stack + frame.gbuf_len] = a2

                // Pick smallest buddy order holding size_bytes (order 0..10 -> 4 KiB..4 MiB; never dip into recovery reserve!)
                a0 = 0
                a1 = typ.PAGE_SIZE
                while a1 <u a2 do
                    a0 += 1
                    a1 <<= 1
                end
                mem64[stack + frame.gbuf_ord] = a0
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    mem64[stack + frame.err_s] = r1
                    goto .unlock_fail
                end
                movi @a1, typ.GROUDON_HHDM_BASE
                r0 += a1
                mem64[stack + frame.gbuf_va] = r0

                // Copy VmObj pages into contiguous gbuf_va (8-byte words -> 8x faster under core_lock!)
                t0 = vidx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                a2 = mem64[t0 + st.VmObjRec.pages_pa_va]
                a3 = mem64[stack + frame.gbuf_len]
                a4 = 0
                while a4 <u a3 do
                    t0 = a4
                    t0 >>= typ.PAGE_SHIFT
                    a0 = mem64[a2 + t0 * 8]
                    movi @t1, typ.GROUDON_HHDM_BASE
                    a0 += t1
                    a1 = mem64[stack + frame.gbuf_va]
                    a1 += a4
                    t0 = 0
                    movi @a5, typ.PAGE_SIZE
                    while t0 <u a5 do
                        t1 = mem64[a0 + t0]
                        mem64[a1 + t0] = t1
                        t0 += 8
                    end
                    a4 += a5
                end

                // Release core_lock before core_spawn_from_gex_buf (which acquires core_lock & runs TLB shootdown!)
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                addr @t0, spawn_desc_buf
                a0 := jidx
                a1 = mem64[stack + frame.gbuf_va]
                a2 = mem64[stack + frame.gbuf_len]
                a3 = mem64[t0 + st.ProcSpawnDesc.entry_arg]
                a4 = mem64[t0 + st.ProcSpawnDesc.stack_bytes]
                a5 = st.SPAWN_SUSPENDED                 // hold child suspended until HandleGrant[] finishes!
                invoke core_spawn_from_gex_buf
                child_p := r0
                mem64[stack + frame.err_s] = r1

                // Free temp contiguous GEX buffer
                a0 = mem64[stack + frame.gbuf_va]
                movi @t0, typ.GROUDON_HHDM_BASE
                a0 -= t0
                a1 = mem64[stack + frame.gbuf_ord]
                invoke pmm.pmm_free_order

                t0 = mem64[stack + frame.err_s]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end

                // Apply HandleGrant[] and grant caller a Handle to the new child Proc
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a5 = 0
                t1 = mem64[stack + frame.grants_n]
                while a5 <u t1 do
                    t0 = a5
                    movi @t1, st.HandleGrant.SIZE
                    t0 *= t1
                    addr @t1, spawn_grants_buf
                    t0 += t1
                    mem64[stack + frame.gbuf_va] = t0   // reuse dead local for &grants[a5]
                    a0 := caller_p
                    a1 = mem64[t0 + st.HandleGrant.src_handle]
                    a2 = 0
                    a3 = typ.RIGHT_TRANSFER
                    invoke core_handle_resolve_locked
                    if r1 == err.OK then
                        t0 = mem64[stack + frame.gbuf_va]
                        a0 := caller_p
                        a1 = mem64[t0 + st.HandleGrant.src_handle]
                        a1 &= 0xffff
                        invoke handle_slot_ptr
                        mem64[stack + frame.gbuf_len] = r0 // reuse dead local for src *HandleEntry
                        t0 = mem64[stack + frame.gbuf_va]
                        a2 = mem16[r0 + st.HandleEntry.obj_kind]
                        a3 = mem16[r0 + st.HandleEntry.obj_idx]
                        a4:32 = mem32[r0 + st.HandleEntry.rights]
                        t1:32 = mem32[t0 + st.HandleGrant.rights_mask]
                        a4 &= t1
                        a0 := child_p
                        a1:32 = mem32[t0 + st.HandleGrant.dst_slot]
                        invoke core_handle_alloc_at_locked
                        t0 = mem64[stack + frame.gbuf_va]
                        t1:32 = mem32[t0 + st.HandleGrant.flags]
                        t1 &= st.GRANT_MOVE
                        a2 = mem64[stack + frame.gbuf_len]
                        if t1 ~= 0 then
                            t1 = 0
                            mem16[a2 + st.HandleEntry.obj_kind] = t1
                            t1:32 = mem32[a2 + st.HandleEntry.gen]
                            movi @a0, 0xffffffff
                            if t1:32 <u a0:32 then
                                t1:32 += 1
                                mem32[a2 + st.HandleEntry.gen] = t1:32
                            end
                        else
                            a0 = mem16[a2 + st.HandleEntry.obj_kind]
                            a1 = mem16[a2 + st.HandleEntry.obj_idx]
                            invoke core_obj_ref_inc_locked
                        end
                    end
                    a5 += 1
                    t1 = mem64[stack + frame.grants_n]
                end

                a0 := caller_p
                a1 = typ.OBJ_PROC
                a2 := child_p
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                mem64[stack + frame.out_h] = r0
                mem64[stack + frame.err_s] = r1
                if r1 == err.OK then
                    // Caller's new OBJ_PROC handle holds +1 reference on child_p!
                    t0 = child_p
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ProcObj.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.ProcObj.ref_count] = t1:32
                end

                // Publish child runnable ONLY AFTER all HandleGrant[] entries are installed!
                addr @t0, spawn_desc_buf
                t1:32 = mem32[t0 + st.ProcSpawnDesc.flags]
                t1 &= st.SPAWN_SUSPENDED
                if t1 == 0 then
                    t0 = child_p
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    t1 = st.PROC_ALIVE
                    mem32[t0 + st.ProcObj.state] = t1:32
                    t1:32 = mem32[t0 + st.ProcObj.main_tid]
                    movi @t0, st.ThreadObj.SIZE
                    t1 *= t0
                    addr @t0, threads_pool
                    t1 += t0
                    t0 = st.THREAD_RUNNABLE
                    mem32[t1 + st.ThreadObj.state] = t0:32
                end

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others

                r0 = mem64[stack + frame.out_h]
                r1 = mem64[stack + frame.err_s]
                goto .done

            .unlock_fail:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 = 0
                r1 = mem64[stack + frame.err_s]
            .done:
            end
            ret
        end

    // core_sys_proc_start(arg0=proc_h, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_proc_start
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_sys_proc_start:
        do
            let in_ph @ abi.arg0
            let ph @ abi.s0, pidx @ abi.s1, saved @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                ph = in_ph
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ph
                a2 = typ.OBJ_PROC
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                t0 = r0
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 ~= st.PROC_SUSPENDED then
                    res = err.ERR_INVAL
                    goto .rel
                end
                t1 = st.PROC_ALIVE
                mem32[t0 + st.ProcObj.state] = t1:32
                t1:32 = mem32[t0 + st.ProcObj.main_tid]
                movi @a1, st.ThreadObj.SIZE
                t1 *= a1
                addr @a1, threads_pool
                t1 += a1
                // Guard against stale/dead main_tid before marking RUNNABLE
                a1:32 = mem32[t1 + st.ThreadObj.in_use]
                if a1:32 ~= 0 then
                    a1:32 = mem32[t1 + st.ThreadObj.state]
                    if a1:32 == st.THREAD_BLOCKED then
                        a1 = st.THREAD_RUNNABLE
                        mem32[t1 + st.ThreadObj.state] = a1:32
                    end
                end
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                if res == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_proc_get_vmspace(arg0=proc_h, cpu) -> (ret0=vmspace_h, ret1=err)
    align 4
    contract core_sys_proc_get_vmspace
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    core_sys_proc_get_vmspace:
        do
            let in_ph @ abi.arg0
            let ph @ abi.s0, pidx @ abi.s1, saved @ abi.s2, out_h @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ph = in_ph
                out_h = 0
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ph
                a2 = typ.OBJ_PROC
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                t0 = r0
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                a2:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                ph := a2                                // preserve vmspace_idx across core_handle_alloc_locked!
                a0 := pidx
                a1 = typ.OBJ_VMSPACE
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                res := r1
                if res == err.OK then
                    t0 = ph
                    t0 <<= 6
                    addr @t1, vmspaces_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.VmSpaceRec.ref_count] = t1:32
                end
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_h
                r1 := res
            end
            ret
        end

    // core_sys_proc_exit(arg0=exit_code, cpu) -> reschedules away
    align 4
if_arch aarch64
    contract core_sys_proc_exit
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 448
        stack_net 0
    end
elseif_arch x86
    contract core_sys_proc_exit
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
end
    core_sys_proc_exit:
        do
            let in_code @ abi.arg0
            let code @ abi.s0, pidx @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                code = in_code
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                if pidx == 1 then
                    addr @t0, core_pid1_exit
                    mem64[t0] = code
                end

                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                // Latch immutable clean-exit FaultRecord (FAULT_NONE + exit_status) if not already latched
                t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + st.ProcObj.fault_latched] = t1:32
                    a0 = t0
                    a0 += st.ProcObj.fault_rec
                    a1 = 0
                    t1 = 0
                    while a1 <u 64 do
                        mem64[a0 + a1] = t1
                        a1 += 8
                    end
                    t1 = tt.FAULT_NONE
                    mem32[a0 + tt.FaultRecord.reason] = t1:32
                    mem32[a0 + tt.FaultRecord.exit_status] = code:32
                end
                t1 = st.PROC_EXITED
                mem32[t0 + st.ProcObj.state] = t1:32

                // Mark all threads of this process DEAD
                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                        if t1:32 == pidx:32 then
                            t1 = st.THREAD_DEAD
                            mem32[t0 + st.ThreadObj.state] = t1:32
                        end
                    end
                    a0 += 1
                end

                // Close all open handles (notifying IPC peers!) & notify Ports bound to this Proc!
                a0 := pidx
                a1 = 0                                  // clean exit
                invoke core_proc_close_all_handles_locked
                a0 = typ.OBJ_PROC
                a1 := pidx
                a2 = ipc.SIG_PROC_TERMINATED
                invoke core_ipc_notify_locked

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                a0 := pidx
                invoke core_call_dev_teardown

                a0 = CORE_PROCHALT_VEC
                invoke timer.timer_send_ipi_all_others
                invoke core_sched_resched
                r0 = 0
                r1 = err.OK
            end
            ret
        end

    // core_sys_proc_kill(arg0=proc_h, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_proc_kill
        inputs    abi.arg0, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    core_sys_proc_kill:
        do
            let in_ph @ abi.arg0
            let ph @ abi.s0, pidx @ abi.s1, saved @ abi.s2, target @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                ph = in_ph
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ph
                a2 = typ.OBJ_PROC
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end
                target := r0

                t0 = target
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.ProcObj.fault_latched]
                if t1:32 == 0 then
                    t1 = 1
                    mem32[t0 + st.ProcObj.fault_latched] = t1:32
                    a0 = t0
                    a0 += st.ProcObj.fault_rec
                    t1 = tt.FAULT_KILLED
                    mem32[a0 + tt.FaultRecord.reason] = t1:32
                end
                t1 = st.PROC_FAULTED
                mem32[t0 + st.ProcObj.state] = t1:32

                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.in_use]
                    if t1:32 ~= 0 then
                        t1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                        if t1:32 == target:32 then
                            t1 = st.THREAD_DEAD
                            mem32[t0 + st.ThreadObj.state] = t1:32
                        end
                    end
                    a0 += 1
                end
                a0 := target
                a1 = 1                                  // abrupt proc_kill -> STREAM_ABORT!
                invoke core_proc_close_all_handles_locked
                a0 = typ.OBJ_PROC
                a1 := target
                a2 = ipc.SIG_PROC_TERMINATED
                invoke core_ipc_notify_locked
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                if res == err.OK then
                    a0 := target
                    invoke core_call_dev_teardown
                    a0 = CORE_PROCHALT_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_proc_fault_info(arg0=proc_h, arg1=out_user_va, cpu) -> (ret0=64, ret1=err)
    // Non-destructive! Returns ERR_AGAIN while ALIVE, 64B zeroed (FAULT_NONE) if EXITED, immutable 64B FaultRecord if FAULTED.
    align 4
    contract core_sys_proc_fault_info
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_sys_proc_fault_info:
        do
            let in_ph @ abi.arg0, in_uva @ abi.arg1
            let ph @ abi.s0, uva @ abi.s1, pidx @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fbuf: u8[64]), align 16
                ph = in_ph
                uva = in_uva
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ph
                a2 = typ.OBJ_PROC
                a3 = typ.RIGHT_INSPECT
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end

                t0 = r0
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.ProcObj.state]
                if t1:32 == st.PROC_ALIVE then
                    res = err.ERR_AGAIN
                    goto .rel
                end
                if t1:32 == st.PROC_SUSPENDED then
                    res = err.ERR_AGAIN
                    goto .rel
                end

                // Snapshot immutable 64B FaultRecord (both clean PROC_EXITED w/ exit_status & PROC_FAULTED!)
                addr_stack @a0, frame.fbuf
                a1 = 0
                t0 += st.ProcObj.fault_rec
                while a1 <u 64 do
                    t1 = mem64[t0 + a1]
                    mem64[a0 + a1] = t1
                    a1 += 8
                end
                res = err.OK
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end
                a0 := uva
                addr_stack @a1, frame.fbuf
                a2 = 64
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                r0 = 64
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_thread_create(arg0=proc_h, arg1=pc, arg2=sp, arg3=arg0_val, arg4=tls, cpu) -> (ret0=tid_id, ret1=err)
    align 4
    contract core_sys_thread_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
    core_sys_thread_create:
        do
            let in_ph @ abi.arg0, in_pc @ abi.arg1, in_sp @ abi.arg2, in_ua @ abi.arg3, in_tls @ abi.arg4
            let pidx @ abi.s0, saved @ abi.s1, out_tid @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ph_s: u64, pc_s: u64, sp_s: u64, ua_s: u64, tls_s: u64), align 16
                mem64[stack + frame.ph_s] = in_ph
                mem64[stack + frame.pc_s] = in_pc
                mem64[stack + frame.sp_s] = in_sp
                mem64[stack + frame.ua_s] = in_ua
                mem64[stack + frame.tls_s] = in_tls
                out_tid = 0

                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 = mem64[stack + frame.ph_s]
                a2 = typ.OBJ_PROC
                a3 = typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    res := r1
                    goto .rel
                end

                a0 := r0
                a1 = mem64[stack + frame.pc_s]
                a2 = mem64[stack + frame.sp_s]
                a3 = mem64[stack + frame.ua_s]
                a4 = mem64[stack + frame.tls_s]
                a5 = 1
                invoke core_thread_alloc_locked
                out_tid := r0
                res := r1
            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                if res == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := out_tid
                r1 := res
            end
            ret
        end

    // core_sys_thread_exit(cpu) — marks current thread DEAD and reschedules away
    align 4
if_arch aarch64
    contract core_sys_thread_exit
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 448
        stack_net 0
    end
elseif_arch x86
    contract core_sys_thread_exit
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
end
    core_sys_thread_exit:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                t0:32 = mem32[t1 + t0 * 4]
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                t1 = st.THREAD_DEAD
                mem32[t0 + st.ThreadObj.state] = t1:32
                invoke core_sched_resched
                r0 = 0
                r1 = err.OK
            end
            ret
        end

    // core_sys_futex_wait(arg0=user_va, arg1=expected_u32, arg2=deadline_ns, cpu) -> (ret0=0, ret1=err)
    align 4
if_arch aarch64
    contract core_sys_futex_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 512
        stack_net 0
    end
elseif_arch x86
    contract core_sys_futex_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
end
    core_sys_futex_wait:
        do
            let in_va @ abi.arg0, in_exp @ abi.arg1, in_dl @ abi.arg2
            let uva @ abi.s0, exp @ abi.s1, dline @ abi.s2, vmo_id @ abi.s3, obj_off @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_va
            t0 &= 3
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, sp_id: u64, tid_s: u64, pidx_s: u64), align 16
                uva = in_va
                exp = in_exp
                dline = in_dl

                // Resolve (VmObj ID, offset) under core_lock
                invoke core_cur_proc_idx
                mem64[stack + frame.pidx_s] = r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                t0 = mem64[stack + frame.pidx_s]
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                a0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                t0 = a0
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                t1 = mem64[t0 + st.VmSpaceRec.id]
                mem64[stack + frame.sp_id] = t1

                a1 := uva
                invoke core_vm_resolve_futex_locked
                vmo_id := r0
                obj_off := r1

                addr @a0, core_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                if vmo_id == 0 then
                    r0 = 0
                    r1 = err.ERR_FAULT
                    goto .done
                end

                // Check already-expired deadline before parking
                if dline ~= 0 then
                    invoke timer.timer_now_ns
                    if r0 >=u dline then
                        r0 = 0
                        r1 = err.ERR_TIMED_OUT
                        goto .done
                    end
                end

                // Atomic compare-and-park under futex_lock using single 32-bit uaccess_read_u32!
                addr @a0, futex_lock
                a1 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                a0 := uva
                invoke uacc.uaccess_read_u32
                if r1 ~= err.OK then
                    addr @a0, futex_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_release
                    r0 = 0
                    r1 = err.ERR_FAULT
                    goto .done
                end
                if r0:32 ~= exp:32 then
                    addr @a0, futex_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_WAITQUEUE
                    invoke lck.lock_release
                    r0 = 0
                    r1 = err.ERR_AGAIN
                    goto .done
                end

                // Park current thread on (vmo_id, obj_off)
                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                t0:32 = mem32[t1 + t0 * 4]
                mem64[stack + frame.tid_s] = t0
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                mem64[t0 + st.ThreadObj.futex_vmo_id] = vmo_id
                mem64[t0 + st.ThreadObj.futex_off] = obj_off
                t1 = mem64[stack + frame.sp_id]
                mem64[t0 + st.ThreadObj.futex_space_id] = t1
                mem64[t0 + st.ThreadObj.wake_deadline] = dline
                t1 = err.ERR_AGAIN
                mem32[t0 + st.ThreadObj.futex_result] = t1:32
                t1 = st.THREAD_BLOCKED
                mem32[t0 + st.ThreadObj.state] = t1:32

                addr @a0, futex_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_release

                // Yield CPU until woken by futex_wake / timeout / vm_unmap!
                invoke core_sched_resched

                // Return wake result (sign-extended i32)
                t0 = mem64[stack + frame.tid_s]
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                r1:32 = mem32[t0 + st.ThreadObj.futex_result]
                if_arch x86
                    movsxd @r1, @r1:32
                elseif_arch aarch64
                    sxtw @r1, @r1:32
                end
                r0 = 0
            .done:
            end
            ret
        end

    // core_sys_futex_wake(arg0=user_va, arg1=max_wake, cpu) -> (ret0=woken_count, ret1=err)
    align 4
    contract core_sys_futex_wake
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_sys_futex_wake:
        do
            let in_va @ abi.arg0, in_max @ abi.arg1
            let uva @ abi.s0, maxw @ abi.s1, vmo_id @ abi.s2, obj_off @ abi.s3, woken @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = in_va
            t0 &= 3
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(saved: u64, pidx_s: u64), align 16
                uva = in_va
                maxw = in_max
                woken = 0

                invoke core_cur_proc_idx
                mem64[stack + frame.pidx_s] = r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                t0 = mem64[stack + frame.pidx_s]
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                a0:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                a1 := uva
                invoke core_vm_resolve_futex_locked
                vmo_id := r0
                obj_off := r1

                addr @a0, core_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                if vmo_id == 0 then
                    r0 = 0
                    r1 = err.ERR_FAULT
                    goto .done
                end

                addr @a0, futex_lock
                a1 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                a0 = 0
                while a0 <u st.MAX_THREADS do
                    if woken >=u maxw then
                        goto .wake_done
                    end
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        t1 = mem64[t0 + st.ThreadObj.futex_vmo_id]
                        if t1 == vmo_id then
                            t1 = mem64[t0 + st.ThreadObj.futex_off]
                            if t1 == obj_off then
                                t1 = 0
                                mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                t1 = err.OK
                                mem32[t0 + st.ThreadObj.futex_result] = t1:32
                                t1 = st.THREAD_RUNNABLE
                                mem32[t0 + st.ThreadObj.state] = t1:32
                                woken += 1
                            end
                        end
                    end
                    a0 += 1
                end
            .wake_done:
                addr @a0, futex_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_WAITQUEUE
                invoke lck.lock_release

                if woken ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := woken
                r1 = err.OK
            .done:
            end
            ret
        end

    // =========================================================================
    // M5 IPC Engine: Ports, Timers, Coalescing Bindings, ChannelEnd & ByteStream
    // Strict Lock Order: core_lock(1) -> ipc_lock(5) -> futex_lock(6) -> sched_lock(7) -> pmm_lock(8)
    // =========================================================================

    // core_port_wake_waiters_ipc_locked(arg0=port_idx, cpu) — caller holds ipc_lock(5)
    align 4
    contract core_port_wake_waiters_ipc_locked
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_port_wake_waiters_ipc_locked:
        do
            let in_pi @ abi.arg0
            let pi @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                pi = in_pi
                pi += 1                                 // port_wait_idx = port_idx + 1

                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                saved := r0

                a0 = 0
                while a0 <u st.MAX_THREADS do
                    t0 = a0
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ThreadObj.state]
                    if t1:32 == st.THREAD_BLOCKED then
                        t1:32 = mem32[t0 + st.ThreadObj.port_wait_idx]
                        if t1:32 == pi:32 then
                            t1 = 0
                            mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                            mem64[t0 + st.ThreadObj.wake_deadline] = t1
                            t1 = st.THREAD_RUNNABLE
                            mem32[t0 + st.ThreadObj.state] = t1:32
                        end
                    end
                    a0 += 1
                end

                addr @a0, sched_lock
                a1 := saved
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release
            end
            ret
        end

    // core_port_push_ev_ipc_locked(arg0=port_idx, arg1=ev_src_ptr, arg2=consume_resv) -> ret0=cq_slot_idx
    // Caller holds ipc_lock(5) and guarantees (cq_head - cq_tail) < cq_cap!
    align 4
    contract core_port_push_ev_ipc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    core_port_push_ev_ipc_locked:
        do
            let pidx @ abi.arg0, src @ abi.arg1, cresv @ abi.arg2
            let p @ abi.arg3, dst @ abi.arg4, sv_cr @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            sv_cr := cresv                              // preserve consume_resv across x86 div rdx clobber!
            p = pidx
            p <<= 6
            addr @t0, port_rings_pool
            dst = p
            dst += t0                                   // dst = &port_rings_pool[pidx]
            t0:32 = mem32[dst + PortRingState.attached]
            if t0:32 ~= 0 then
                // Mapped SPSC CQ ring mode: write 64B event at cq_page0_va + 128 + ((cq_head & mask) << 6)!
                t0:32 = mem32[dst + PortRingState.cq_head]
                t1 = mem16[dst + PortRingState.cq_mask]
                r0 = t0
                r0 &= t1
                r0 <<= 6
                r0 += ipc.PortRingHeader.SIZE
                t1 = mem64[dst + PortRingState.cq_page0_va]
                t1 += r0                                // target slot VA
                r0 = 0
                while r0 <u ipc.PortEvent.SIZE do
                    p = mem64[src + r0]
                    mem64[t1 + r0] = p
                    r0 += 8
                end
                t0:32 += 1
                mem32[dst + PortRingState.cq_head] = t0:32
                if_arch aarch64
                    dmb ish
                elseif_arch x86
                    sfence
                end
                t1 = mem64[dst + PortRingState.cq_page0_va]
                mem32[t1 + ipc.PortRingHeader.head] = t0:32
                p = pidx
                p <<= 6
                addr @t1, ports_pool
                p += t1
                if sv_cr ~= 0 then
                    t1:32 = mem32[p + ipc.PortObj.cq_reserved]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[p + ipc.PortObj.cq_reserved] = t1:32
                    end
                end
                r0 := t0
                ret
            end

            addr @t0, ports_pool
            p += t0

            t0:32 = mem32[p + ipc.PortObj.cq_head]
            t1:32 = mem32[p + ipc.PortObj.cq_cap]
            // slot = cq_head % cq_cap
            if_arch x86
                mov eax, @t0:32
                mov r9d, @t1:32
                xor edx, edx
                div r9d
                mov @t0:32, edx
            elseif_arch aarch64
                udiv w0, @t0:32, @t1:32
                msub @t0:32, w0, @t1:32, @t0:32
            end
            // Copy 64B PortEvent into cq_va + slot*64
            dst = t0
            dst <<= 6
            t1 = mem64[p + ipc.PortObj.cq_va]
            dst += t1
            r0 = 0
            while r0 <u ipc.PortEvent.SIZE do
                t1 = mem64[src + r0]
                mem64[dst + r0] = t1
                r0 += 8
            end

            t1:32 = mem32[p + ipc.PortObj.cq_head]
            t1:32 += 1
            mem32[p + ipc.PortObj.cq_head] = t1:32

            if sv_cr ~= 0 then
                t1:32 = mem32[p + ipc.PortObj.cq_reserved]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[p + ipc.PortObj.cq_reserved] = t1:32
                end
            end
            r0 := t0
            ret
        end

    // core_port_cq_check_ipc_locked(arg0=port_idx, arg1=need) -> ret0=OK, ERR_AGAIN, or ERR_INVAL
    // Unified CQ headroom check calling Hydro pilot `rmath.ring_validate_cq_tail` & `rmath.ring_cq_can_reserve`!
    align 4
    contract core_port_cq_check_ipc_locked
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    core_port_cq_check_ipc_locked:
        do
            let p @ abi.s0, pr @ abi.s1, need @ abi.s2, ut @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                need = a1
                p = a0
                p <<= 6
                pr = p
                addr @t0, ports_pool
                p += t0
                addr @t0, port_rings_pool
                pr += t0

                t0:32 = mem32[pr + PortRingState.attached]
                if t0:32 ~= 0 then
                    t1 = mem64[pr + PortRingState.cq_page0_va]
                    ut:32 = mem32[t1 + ipc.PortRingHeader.tail]
                    if_arch aarch64
                        dmb ishld
                    elseif_arch x86
                        lfence
                    end
                    a0 := ut
                    a1:32 = mem32[pr + PortRingState.seen_cq_tail]
                    a2:32 = mem32[pr + PortRingState.cq_head]
                    invoke rmath.ring_validate_cq_tail
                    if r1 ~= err.OK then
                        r0 := r1
                        goto .done
                    end
                    mem32[pr + PortRingState.seen_cq_tail] = ut:32
                    a0 := r0                            // in_flight
                    a1:32 = mem32[p + ipc.PortObj.cq_reserved]
                    a2 := need
                    a3 = mem16[pr + PortRingState.cq_cap]
                    invoke rmath.ring_cq_can_reserve
                    goto .done
                end

                // Copy-mode Port CQ headroom via Hydro `rmath.ring_cq_can_reserve`!
                a0:32 = mem32[p + ipc.PortObj.cq_head]
                a1:32 = mem32[p + ipc.PortObj.cq_tail]
                a0:32 -= a1:32
                a1:32 = mem32[p + ipc.PortObj.cq_reserved]
                a2 := need
                a3:32 = mem32[p + ipc.PortObj.cq_cap]
                invoke rmath.ring_cq_can_reserve
            .done:
            end
            ret
        end

    // core_console_poll_rx_ipc_locked(cpu) — caller holds ipc_lock(5); drains hardware UART RX into console_rx_buf & signals SIG_READABLE!
    align 4
    contract core_console_poll_rx_ipc_locked
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_console_poll_rx_ipc_locked:
        do
            let got @ abi.s0, bch @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                got = 0
            .rx_drain:
                invoke serial.try_read_byte
                if r1 == 0 then
                    goto .rx_done
                end
                bch := r0
                addr @t0, console_rx_head
                a0:32 = mem32[t0]
                addr @t1, console_rx_tail
                a1:32 = mem32[t1]
                a2 = a0
                a2 -= a1
                if a2 <u 256 then
                    a1 = a0
                    a1 &= 255
                    addr @t1, console_rx_buf
                    mem8[t1 + a1] = bch
                    a0:32 += 1
                    mem32[t0] = a0:32
                    got = 1
                end
                goto .rx_drain
            .rx_done:
                if got ~= 0 then
                    a0 = typ.OBJ_BYTE_STREAM
                    a1 = CONSOLE_STREAM_IDX
                    a2 = ipc.SIG_READABLE
                    invoke core_port_notify_ipc_locked
                end
            end
            ret
        end

    // core_port_notify_ipc_locked(arg0=target_kind, arg1=target_idx, arg2=sig_mask, cpu) — caller holds ipc_lock(5)
    align 4
    contract core_port_notify_ipc_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    core_port_notify_ipc_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1, in_sig @ abi.arg2
            let tk @ abi.s0, tidx @ abi.s1, sig @ abi.s2, bi @ abi.s3, bptr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[64]), align 16
                tk = in_k
                tidx = in_idx
                sig = in_sig
                bi = 0
                while bi <u ipc.MAX_PORT_BINDS do
                    bptr = bi
                    movi @t0, ipc.PortBindRec.SIZE
                    bptr *= t0
                    addr @t0, binds_pool
                    bptr += t0

                    t0:32 = mem32[bptr + ipc.PortBindRec.in_use]
                    if t0:32 == 0 then
                        goto .nb
                    end
                    t0 = mem16[bptr + ipc.PortBindRec.target_kind]
                    if t0 ~= tk then
                        goto .nb
                    end
                    t0 = mem16[bptr + ipc.PortBindRec.target_idx]
                    if t0 ~= tidx then
                        goto .nb
                    end
                    t0:32 = mem32[bptr + ipc.PortBindRec.signals]
                    t0 &= sig
                    if t0 == 0 then
                        goto .nb
                    end

                    // Matched binding! Coalesce if already enqueued, else convert pre-reserved credit into PORT_EV_READY!
                    t1:32 = mem32[bptr + ipc.PortBindRec.enqueued]
                    if t1:32 ~= 0 then
                        a0:32 = mem32[bptr + ipc.PortBindRec.port_idx]
                        a0 <<= 6
                        addr @a1, ports_pool
                        a0 += a1
                        a0 = mem64[a0 + ipc.PortObj.cq_va]
                        a1:32 = mem32[bptr + ipc.PortBindRec.cq_slot_idx]
                        a1 <<= 6
                        a0 += a1
                        t1 = mem64[a0 + ipc.PortEvent.result0]
                        t1 |= t0
                        mem64[a0 + ipc.PortEvent.result0] = t1
                        t1 = mem16[a0 + ipc.PortEvent.flags]
                        t1 |= ipc.EV_F_COALESCED
                        a2 = t0
                        a2 &= ipc.SIG_PEER_CLOSED
                        if a2 ~= 0 then
                            t1 |= ipc.EV_F_PEER_CLOSED
                        end
                        mem16[a0 + ipc.PortEvent.flags] = t1
                    else
                        // Build 64B PORT_EV_READY on stack
                        addr_stack @a1, frame.ev
                        a2 = 0
                        t1 = 0
                        while a2 <u 64 do
                            mem64[a1 + a2] = t1
                            a2 += 8
                        end
                        t1 = mem64[bptr + ipc.PortBindRec.user_key]
                        mem64[a1 + ipc.PortEvent.user_key] = t1
                        t1 = ipc.PORT_EV_READY
                        mem16[a1 + ipc.PortEvent.kind] = t1
                        t1 = 0
                        a2 = t0
                        a2 &= ipc.SIG_PEER_CLOSED
                        if a2 ~= 0 then
                            t1 |= ipc.EV_F_PEER_CLOSED
                        end
                        mem16[a1 + ipc.PortEvent.flags] = t1
                        mem64[a1 + ipc.PortEvent.result0] = t0

                        a0:32 = mem32[bptr + ipc.PortBindRec.port_idx]
                        a2 = 1                          // consume binding's pre-reserved CQ credit!
                        invoke core_port_push_ev_ipc_locked
                        mem32[bptr + ipc.PortBindRec.cq_slot_idx] = r0:32
                        t1 = 1
                        mem32[bptr + ipc.PortBindRec.enqueued] = t1:32
                    end

                    a0:32 = mem32[bptr + ipc.PortBindRec.port_idx]
                    invoke core_port_wake_waiters_ipc_locked
                .nb:
                    bi += 1
                end
            end
            ret
        end

    // core_ipc_notify_locked(arg0=target_kind, arg1=target_idx, arg2=sig_mask, cpu)
    // Safe to call while holding core_lock(1) (acquires ipc_lock(5) -> sched_lock(7)).
    align 4
    contract core_ipc_notify_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    core_ipc_notify_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1, in_sig @ abi.arg2
            let tk @ abi.s0, tidx @ abi.s1, sig @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                tk = in_k
                tidx = in_idx
                sig = in_sig

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                a0 := tk
                a1 := tidx
                a2 := sig
                invoke core_port_notify_ipc_locked

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            end
            ret
        end

    // core_ipc_poll_timers(arg0=now_ns, cpu) — expires armed PortTimers under ipc_lock(5) BEFORE sched_lock(7)!
    align 4
    contract core_ipc_poll_timers
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_ipc_poll_timers:
        do
            let in_now @ abi.arg0
            let now @ abi.s0, saved @ abi.s1, ti @ abi.s2, tptr @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ev: u8[64]), align 16
                now = in_now

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                ti = 0
                while ti <u ipc.MAX_PORT_TIMERS do
                    tptr = ti
                    movi @t0, ipc.PortTimerRec.SIZE
                    tptr *= t0
                    addr @t0, timers_pool
                    tptr += t0

                    t0:32 = mem32[tptr + ipc.PortTimerRec.in_use]
                    if t0:32 == 1 then
                        t0 = mem64[tptr + ipc.PortTimerRec.deadline_ns]
                        if now >=u t0 then
                            // Atomically claim timer (wins race vs port_cancel -> emits exactly 1 OK event!)
                            t1 = 0
                            mem32[tptr + ipc.PortTimerRec.in_use] = t1:32

                            addr_stack @a1, frame.ev
                            a2 = 0
                            while a2 <u 64 do
                                mem64[a1 + a2] = t1
                                a2 += 8
                            end
                            t1 = mem64[tptr + ipc.PortTimerRec.user_key]
                            mem64[a1 + ipc.PortEvent.user_key] = t1
                            t1 = mem64[tptr + ipc.PortTimerRec.req_id]
                            mem64[a1 + ipc.PortEvent.req_id] = t1
                            t1 = ipc.PORT_EV_TIMER
                            mem16[a1 + ipc.PortEvent.kind] = t1
                            mem64[a1 + ipc.PortEvent.result0] = now

                            a0:32 = mem32[tptr + ipc.PortTimerRec.port_idx]
                            a2 = 1                      // consume timer's pre-reserved CQ credit!
                            invoke core_port_push_ev_ipc_locked

                            a0:32 = mem32[tptr + ipc.PortTimerRec.port_idx]
                            invoke core_port_wake_waiters_ipc_locked
                        end
                    end
                    ti += 1
                end

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            end
            ret
        end

    // core_obj_ref_inc_locked(arg0=obj_kind, arg1=obj_idx, cpu) — caller holds core_lock(1)
    align 4
    contract core_obj_ref_inc_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_obj_ref_inc_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1
            let ok @ abi.s0, oidx @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // Fast path: core_lock-owned objects (Proc, Job, VmSpace, VmObj)
            if in_k == typ.OBJ_PROC then
                t0 = in_idx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.ProcObj.ref_count]
                t1:32 += 1
                mem32[t0 + st.ProcObj.ref_count] = t1:32
                ret
            elseif in_k == typ.OBJ_JOB then
                t0 = in_idx
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                addr @t1, jobs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.JobObj.ref_count]
                t1:32 += 1
                mem32[t0 + st.JobObj.ref_count] = t1:32
                ret
            elseif in_k == typ.OBJ_VMSPACE then
                t0 = in_idx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                t1:32 += 1
                mem32[t0 + st.VmSpaceRec.ref_count] = t1:32
                ret
            elseif in_k == typ.OBJ_VMOBJ then
                t0 = in_idx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                t1:32 += 1
                mem32[t0 + st.VmObjRec.ref_count] = t1:32
                ret
            end

            if in_k ~= typ.OBJ_CHANNEL_END then
                if in_k ~= typ.OBJ_BYTE_STREAM then
                    if in_k ~= typ.OBJ_PORT then
                        ret
                    end
                end
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ok = in_k
                oidx = in_idx

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                if ok == typ.OBJ_CHANNEL_END then
                    t0 = oidx
                    movi @t1, ipc.ChanEndRec.SIZE
                    t0 *= t1
                    addr @t1, chans_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + ipc.ChanEndRec.ref_count] = t1:32
                elseif ok == typ.OBJ_PORT then
                    t0 = oidx
                    t0 <<= 6
                    addr @t1, ports_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.PortObj.ref_count]
                    t1:32 += 1
                    mem32[t0 + ipc.PortObj.ref_count] = t1:32
                elseif oidx >=u 2 then
                    t0 = oidx
                    movi @t1, ipc.StreamEndRec.SIZE
                    t0 *= t1
                    addr @t1, streams_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.StreamEndRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + ipc.StreamEndRec.ref_count] = t1:32
                end

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            end
            ret
        end

    // core_obj_ref_dec_locked(arg0=obj_kind, arg1=obj_idx, arg2=abrupt, cpu) — caller holds core_lock(1)
    // On last handle drop for ChannelEnd / ByteStream, sets peer.peer_closed = 1 (and aborted = 1 if abrupt!)
    align 4
    contract core_obj_ref_dec_locked
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_obj_ref_dec_locked:
        do
            let in_k @ abi.arg0, in_idx @ abi.arg1, in_ab @ abi.arg2
            let ok @ abi.s0, oidx @ abi.s1, saved @ abi.s2, ab @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // Fast path: core_lock-owned objects (Proc, Job, VmSpace, VmObj); actual destruction deferred to reaper!
            if in_k == typ.OBJ_PROC then
                t0 = in_idx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.ProcObj.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.ProcObj.ref_count] = t1:32
                end
                ret
            elseif in_k == typ.OBJ_JOB then
                t0 = in_idx
                movi @t1, st.JobObj.SIZE
                t0 *= t1
                addr @t1, jobs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.JobObj.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.JobObj.ref_count] = t1:32
                end
                ret
            elseif in_k == typ.OBJ_VMSPACE then
                t0 = in_idx
                t0 <<= 6
                addr @t1, vmspaces_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmSpaceRec.ref_count] = t1:32
                end
                ret
            elseif in_k == typ.OBJ_VMOBJ then
                t0 = in_idx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end
                ret
            end

            if in_k ~= typ.OBJ_CHANNEL_END then
                if in_k ~= typ.OBJ_BYTE_STREAM then
                    if in_k ~= typ.OBJ_PORT then
                        ret
                    end
                end
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(p_free: u64, cq_pa: u64, j_i: u64, sv_i: u64, cv_i: u64), align 16
                ok = in_k
                oidx = in_idx
                ab = in_ab
                t0 = 0
                mem64[stack + frame.p_free] = t0
                mem64[stack + frame.sv_i] = t0
                mem64[stack + frame.cv_i] = t0

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                if ok == typ.OBJ_PORT then
                    t0 = oidx
                    t0 <<= 6
                    addr @t1, ports_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.PortObj.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + ipc.PortObj.ref_count] = t1:32
                        if t1:32 == 0 then
                            t1 = 0
                            mem32[t0 + ipc.PortObj.in_use] = t1:32
                            a0:32 = mem32[t0 + ipc.PortObj.owner_job_idx]
                            mem64[stack + frame.j_i] = a0
                            a0 = mem64[t0 + ipc.PortObj.cq_va]
                            movi @t1, typ.GROUDON_HHDM_BASE
                            a0 -= t1
                            mem64[stack + frame.cq_pa] = a0
                            t1 = 1
                            mem64[stack + frame.p_free] = t1
                            // Clear any PortBindRec & PortTimerRec belonging to this dying Port!
                            a0 = 0
                            t1 = 0
                            while a0 <u ipc.MAX_PORT_BINDS do
                                a1 = a0
                                movi @a2, ipc.PortBindRec.SIZE
                                a1 *= a2
                                addr @a2, binds_pool
                                a1 += a2
                                a2:32 = mem32[a1 + ipc.PortBindRec.in_use]
                                if a2:32 ~= 0 then
                                    a2:32 = mem32[a1 + ipc.PortBindRec.port_idx]
                                    if a2:32 == oidx:32 then
                                        mem32[a1 + ipc.PortBindRec.in_use] = t1:32
                                    end
                                end
                                a0 += 1
                            end
                            a0 = 0
                            while a0 <u ipc.MAX_PORT_TIMERS do
                                a1 = a0
                                movi @a2, ipc.PortTimerRec.SIZE
                                a1 *= a2
                                addr @a2, timers_pool
                                a1 += a2
                                a2:32 = mem32[a1 + ipc.PortTimerRec.in_use]
                                if a2:32 ~= 0 then
                                    a2:32 = mem32[a1 + ipc.PortTimerRec.port_idx]
                                    if a2:32 == oidx:32 then
                                        mem32[a1 + ipc.PortTimerRec.in_use] = t1:32
                                    end
                                end
                                a0 += 1
                            end
                            // Detach attached rings if present
                            t0 = oidx
                            t0 <<= 6
                            addr @t1, port_rings_pool
                            t0 += t1
                            t1:32 = mem32[t0 + PortRingState.attached]
                            if t1:32 ~= 0 then
                                a0:32 = mem32[t0 + PortRingState.sq_vmo_idx]
                                mem64[stack + frame.sv_i] = a0
                                a0:32 = mem32[t0 + PortRingState.cq_vmo_idx]
                                mem64[stack + frame.cv_i] = a0
                                a0 = 0
                                t1 = 0
                                while a0 <u PortRingState.SIZE do
                                    mem64[t0 + a0] = t1
                                    a0 += 8
                                end
                            end
                        end
                    end
                elseif ok == typ.OBJ_CHANNEL_END then
                    t0 = oidx
                    movi @t1, ipc.ChanEndRec.SIZE
                    t0 *= t1
                    addr @t1, chans_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + ipc.ChanEndRec.ref_count] = t1:32
                        if t1:32 == 0 then
                            a1 = oidx
                            if_arch x86
                                xor @a1, 1
                            elseif_arch aarch64
                                eor @a1, @a1, 1
                            end
                            t0 = a1
                            movi @t1, ipc.ChanEndRec.SIZE
                            t0 *= t1
                            addr @t1, chans_pool
                            t0 += t1
                            t1:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                            if t1:32 == 0 then
                                t1 = 0
                                mem32[t0 + ipc.ChanEndRec.in_use] = t1:32
                                t0 = oidx
                                movi @t1, ipc.ChanEndRec.SIZE
                                t0 *= t1
                                addr @t1, chans_pool
                                t0 += t1
                                t1 = 0
                                mem32[t0 + ipc.ChanEndRec.in_use] = t1:32
                            else
                                t1 = 1
                                mem32[t0 + ipc.ChanEndRec.peer_closed] = t1:32
                                a0 = typ.OBJ_CHANNEL_END
                                a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                                invoke core_port_notify_ipc_locked
                            end
                            goto .clear_obj_binds
                        end
                    end
                elseif oidx >=u 2 then
                    t0 = oidx
                    movi @t1, ipc.StreamEndRec.SIZE
                    t0 *= t1
                    addr @t1, streams_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.StreamEndRec.ref_count]
                    if t1:32 ~= 0 then
                        t1:32 -= 1
                        mem32[t0 + ipc.StreamEndRec.ref_count] = t1:32
                        if t1:32 == 0 then
                            a1 = oidx
                            if_arch x86
                                xor @a1, 1
                            elseif_arch aarch64
                                eor @a1, @a1, 1
                            end
                            t0 = a1
                            movi @t1, ipc.StreamEndRec.SIZE
                            t0 *= t1
                            addr @t1, streams_pool
                            t0 += t1
                            t1:32 = mem32[t0 + ipc.StreamEndRec.ref_count]
                            if t1:32 == 0 then
                                t1 = 0
                                mem32[t0 + ipc.StreamEndRec.in_use] = t1:32
                                t0 = oidx
                                movi @t1, ipc.StreamEndRec.SIZE
                                t0 *= t1
                                addr @t1, streams_pool
                                t0 += t1
                                t1 = 0
                                mem32[t0 + ipc.StreamEndRec.in_use] = t1:32
                            else
                                t1 = 1
                                mem32[t0 + ipc.StreamEndRec.peer_closed] = t1:32
                                if ab ~= 0 then
                                    t1:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                                    t1:32 |= ipc.STREAM_ABORT
                                    mem32[t0 + ipc.StreamEndRec.shut_flags] = t1:32
                                end
                                a0 = typ.OBJ_BYTE_STREAM
                                a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE | ipc.SIG_WRITABLE
                                invoke core_port_notify_ipc_locked
                            end
                        .clear_obj_binds:
                            a0 = 0
                            t1 = 0
                            while a0 <u ipc.MAX_PORT_BINDS do
                                a1 = a0
                                movi @a2, ipc.PortBindRec.SIZE
                                a1 *= a2
                                addr @a2, binds_pool
                                a1 += a2
                                a2:32 = mem32[a1 + ipc.PortBindRec.in_use]
                                if a2:32 ~= 0 then
                                    a2 = mem16[a1 + ipc.PortBindRec.target_kind]
                                    if a2 == ok then
                                        a2 = mem16[a1 + ipc.PortBindRec.target_idx]
                                        if a2 == oidx then
                                            mem32[a1 + ipc.PortBindRec.in_use] = t1:32
                                            a2:32 = mem32[a1 + ipc.PortBindRec.enqueued]
                                            if a2:32 == 0 then
                                                a2:32 = mem32[a1 + ipc.PortBindRec.port_idx]
                                                a2 <<= 6
                                                addr @t0, ports_pool
                                                a2 += t0
                                                t0:32 = mem32[a2 + ipc.PortObj.cq_reserved]
                                                if t0:32 >u 0 then
                                                    t0:32 -= 1
                                                    mem32[a2 + ipc.PortObj.cq_reserved] = t0:32
                                                end
                                            end
                                        end
                                    end
                                end
                                a0 += 1
                            end
                        end
                    end
                end

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                // Complete Port teardown outside ipc_lock (still under core_lock(1)!): unpin ring VmObjs & free CQ page!
                t0 = mem64[stack + frame.p_free]
                if t0 ~= 0 then
                    a1 = 0
                    while a1 <u 2 do
                        if a1 == 0 then
                            t0 = mem64[stack + frame.sv_i]
                        else
                            t0 = mem64[stack + frame.cv_i]
                        end
                        if t0 ~= 0 then
                            t0 <<= 6
                            addr @t1, vmobjs_pool
                            t0 += t1
                            a0 = mem16[t0 + st.VmObjRec.flags]
                            a0 &= ~mm.VMO_F_RING_PINNED
                            mem16[t0 + st.VmObjRec.flags] = a0
                            a0:32 = mem32[t0 + st.VmObjRec.write_maps]
                            if a0:32 ~= 0 then
                                a0:32 -= 1
                                mem32[t0 + st.VmObjRec.write_maps] = a0:32
                            end
                            a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                            if a0:32 ~= 0 then
                                a0:32 -= 1
                                mem32[t0 + st.VmObjRec.ref_count] = a0:32
                            end
                        end
                        a1 += 1
                    end
                    a0 = mem64[stack + frame.cq_pa]
                    a1 = 0
                    invoke pmm.pmm_free_order
                    a0 = mem64[stack + frame.j_i]
                    a1 = typ.PAGE_SIZE
                    invoke core_job_uncharge_locked
                end
            end
            ret
        end

    // core_proc_close_all_handles_locked(arg0=proc_idx, arg1=abrupt, cpu) — caller holds core_lock(1)
    align 4
    contract core_proc_close_all_handles_locked
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_proc_close_all_handles_locked:
        do
            let in_p @ abi.arg0, in_ab @ abi.arg1
            let pidx @ abi.s0, slot @ abi.s1, ab @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pidx = in_p
                ab = in_ab
                slot = 0
                while slot <u st.MAX_HANDLES_PER_PROC do
                    a0 := pidx
                    a1 := slot
                    invoke handle_slot_ptr
                    t1 := r0
                    a0 = mem16[t1 + st.HandleEntry.obj_kind]
                    if a0 ~= 0 then
                        a1 = mem16[t1 + st.HandleEntry.obj_idx]
                        t0 = 0
                        mem16[t1 + st.HandleEntry.obj_kind] = t0
                        a2 := ab
                        invoke core_obj_ref_dec_locked
                    end
                    slot += 1
                end
            end
            ret
        end

    // ---- Port Syscalls (0x30..0x35) ----

    // core_sys_port_create(arg0=job_h, arg1=cq_cap, arg2=flags, cpu) -> (ret0=port_h, ret1=err)
    align 4
    contract core_sys_port_create
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_sys_port_create:
        do
            let in_jh @ abi.arg0, in_cap @ abi.arg1, in_flg @ abi.arg2
            let jh @ abi.s0, cap @ abi.s1, pidx @ abi.s2, saved @ abi.s3, out_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cap == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cap >u ipc.PORT_MAX_CQ then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(jidx: u64, pt_i: u64, cq_pa: u64, res: u64), align 16
                jh = in_jh
                cap = in_cap
                out_h = 0
                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := jh
                a2 = typ.OBJ_JOB
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel
                end
                mem64[stack + frame.jidx] = r0

                // Charge 4 KiB CQ page to Job & allocate zeroed PMM page (allow_reserve = 0!)
                a0 := r0
                a1 = typ.PAGE_SIZE
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel
                end
                a0 = 0
                invoke pmm.pmm_alloc_zero_page
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.jidx]
                    a1 = typ.PAGE_SIZE
                    invoke core_job_uncharge_locked
                    t0 = err.ERR_OOM
                    mem64[stack + frame.res] = t0
                    goto .rel
                end
                mem64[stack + frame.cq_pa] = r0

                // Find free PortObj slot under ipc_lock(5)
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                t1 := r0

                a0 = 0
                while a0 <u ipc.MAX_PORTS do
                    t0 = a0
                    t0 <<= 6
                    addr @a1, ports_pool
                    t0 += a1
                    a2:32 = mem32[t0 + ipc.PortObj.in_use]
                    if a2:32 == 0 then
                        goto .got_pt
                    end
                    a0 += 1
                end
                // Pool exhausted -> unlock ipc_lock, rollback PMM + Job charge!
                addr @a0, ipc_lock
                a1 := t1
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                a0 = mem64[stack + frame.cq_pa]
                a1 = 0
                invoke pmm.pmm_free_order
                a0 = mem64[stack + frame.jidx]
                a1 = typ.PAGE_SIZE
                invoke core_job_uncharge_locked
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .rel

            .got_pt:
                mem64[stack + frame.pt_i] = a0
                a2 = 1
                mem32[t0 + ipc.PortObj.in_use] = a2:32
                a2 = mem64[stack + frame.jidx]
                mem32[t0 + ipc.PortObj.owner_job_idx] = a2:32
                mem32[t0 + ipc.PortObj.cq_cap] = cap:32
                a2 = 0
                mem32[t0 + ipc.PortObj.cq_head] = a2:32
                mem32[t0 + ipc.PortObj.cq_tail] = a2:32
                mem32[t0 + ipc.PortObj.cq_reserved] = a2:32
                mem32[t0 + ipc.PortObj.waiter_count] = a2:32
                movi @a2, typ.GROUDON_HHDM_BASE
                a3 = mem64[stack + frame.cq_pa]
                a2 += a3
                mem64[t0 + ipc.PortObj.cq_va] = a2
                a2 = 1
                mem64[t0 + ipc.PortObj.next_req_id] = a2
                mem32[t0 + ipc.PortObj.ref_count] = a2:32
                // Zero parallel PortRingState[pt_i]
                a2 = mem64[stack + frame.pt_i]
                a2 <<= 6
                addr @a3, port_rings_pool
                a2 += a3
                a3 = 0
                t0 = 0
                while a3 <u PortRingState.SIZE do
                    mem64[a2 + a3] = t0
                    a3 += 8
                end

                addr @a0, ipc_lock
                a1 := t1
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                a0 := pidx
                a1 = typ.OBJ_PORT
                a2 = mem64[stack + frame.pt_i]
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                out_h := r0
                mem64[stack + frame.res] = r1

            .rel:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_h
                r1 = mem64[stack + frame.res]
            end
            ret
        end

    // core_sys_port_bind(arg0=port_h, arg1=target_h, arg2=signals, arg3=user_key, arg4=flags, cpu) -> (ret0=0, ret1=err)
    // Atomic reserve + register + live level sample so exit-before-bind / data-before-bind is NEVER missed (B4 #1)!
    align 4
    contract core_sys_port_bind
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_sys_port_bind:
        do
            let in_ph @ abi.arg0, in_th @ abi.arg1, in_sig @ abi.arg2, in_key @ abi.arg3, in_flg @ abi.arg4
            let pidx @ abi.s0, pt_i @ abi.s1, tk @ abi.s2, tidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_sig == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ph_s: u64, th_s: u64, sig_s: u64, key_s: u64, ipc_s: u64, res: u64), align 16
                mem64[stack + frame.ph_s] = in_ph
                mem64[stack + frame.th_s] = in_th
                mem64[stack + frame.sig_s] = in_sig
                mem64[stack + frame.key_s] = in_key

                invoke core_cur_proc_idx
                pidx := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 = mem64[stack + frame.ph_s]
                a2 = typ.OBJ_PORT
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                pt_i := r0

                a0 := pidx
                a1 = mem64[stack + frame.th_s]
                a2 = 0
                a3 = typ.RIGHT_WAIT
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                tidx := r0

                a0 := pidx
                a1 = mem64[stack + frame.th_s]
                a1 &= 0xffff
                invoke handle_slot_ptr
                tk = mem16[r0 + st.HandleEntry.obj_kind]

                // Acquire ipc_lock(5) while STILL holding core_lock(1) for atomic bind + level sample!
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                mem64[stack + frame.ipc_s] = r0

                // Reserve 1 CQ credit upfront (B4 #3: zero-drop admission; ring-aware!)
                a0 := pt_i
                a1 = 1
                invoke core_port_cq_check_ipc_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_ipc
                end
                t0 = pt_i
                t0 <<= 6
                addr @t1, ports_pool
                t0 += t1

                // Find free PortBindRec slot
                a2 = 0
                while a2 <u ipc.MAX_PORT_BINDS do
                    a0 = a2
                    movi @a1, ipc.PortBindRec.SIZE
                    a0 *= a1
                    addr @a1, binds_pool
                    a0 += a1
                    a1:32 = mem32[a0 + ipc.PortBindRec.in_use]
                    if a1:32 == 0 then
                        goto .got_b
                    end
                    a2 += 1
                end
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .rel_ipc

            .got_b:
                // Commit reservation + register binding
                a1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                a1:32 += 1
                mem32[t0 + ipc.PortObj.cq_reserved] = a1:32

                mem32[a0 + ipc.PortBindRec.port_idx] = pt_i:32
                mem16[a0 + ipc.PortBindRec.target_kind] = tk
                mem16[a0 + ipc.PortBindRec.target_idx] = tidx
                a1 = mem64[stack + frame.sig_s]
                mem32[a0 + ipc.PortBindRec.signals] = a1:32
                a1 = mem64[stack + frame.key_s]
                mem64[a0 + ipc.PortBindRec.user_key] = a1
                a1 = 0
                mem32[a0 + ipc.PortBindRec.enqueued] = a1:32
                mem32[a0 + ipc.PortBindRec.pending_mask] = a1:32
                a1 = 1
                mem32[a0 + ipc.PortBindRec.in_use] = a1:32

                // Atomic live level-check under core_lock(1) + ipc_lock(5)!
                a2 = 0                                  // live_sig_mask
                if tk == typ.OBJ_PROC then
                    t0 = tidx
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    t1:32 = mem32[t0 + st.ProcObj.state]
                    if t1:32 == st.PROC_EXITED then
                        a2 |= ipc.SIG_PROC_TERMINATED
                    elseif t1:32 == st.PROC_FAULTED then
                        a2 |= ipc.SIG_PROC_TERMINATED
                    end
                elseif tk == typ.OBJ_CHANNEL_END then
                    t0 = tidx
                    movi @t1, ipc.ChanEndRec.SIZE
                    t0 *= t1
                    addr @t1, chans_pool
                    t0 += t1
                    a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                    a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                    if a0:32 ~= a1:32 then
                        a2 |= ipc.SIG_READABLE
                    end
                    a0:32 = mem32[t0 + ipc.ChanEndRec.peer_closed]
                    if a0:32 ~= 0 then
                        a2 |= ipc.SIG_PEER_CLOSED
                    else
                        // Check peer writable room
                        t0 = tidx
                        if_arch x86
                            xor @t0, 1
                        elseif_arch aarch64
                            eor @t0, @t0, 1
                        end
                        movi @t1, ipc.ChanEndRec.SIZE
                        t0 *= t1
                        addr @t1, chans_pool
                        t0 += t1
                        a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                        a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                        a0 -= a1
                        a1:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                        if a0 <u a1 then
                            a2 |= ipc.SIG_WRITABLE
                        end
                    end
                elseif tk == typ.OBJ_BYTE_STREAM then
                    if tidx == CONSOLE_STREAM_IDX then
                        invoke core_console_poll_rx_ipc_locked
                        a2 = ipc.SIG_WRITABLE
                        addr @t0, console_rx_head
                        a0:32 = mem32[t0]
                        addr @t0, console_rx_tail
                        a1:32 = mem32[t0]
                        if a0:32 ~= a1:32 then
                            a2 |= ipc.SIG_READABLE
                        end
                    elseif tidx >=u 2 then
                        t0 = tidx
                        movi @t1, ipc.StreamEndRec.SIZE
                        t0 *= t1
                        addr @t1, streams_pool
                        t0 += t1
                        a0:32 = mem32[t0 + ipc.StreamEndRec.head]
                        a1:32 = mem32[t0 + ipc.StreamEndRec.tail]
                        if a0:32 ~= a1:32 then
                            a2 |= ipc.SIG_READABLE
                        end
                        a0:32 = mem32[t0 + ipc.StreamEndRec.peer_closed]
                        if a0:32 ~= 0 then
                            t1 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                            a2 |= t1
                        else
                            t0 = tidx
                            if_arch x86
                                xor @t0, 1
                            elseif_arch aarch64
                                eor @t0, @t0, 1
                            end
                            movi @t1, ipc.StreamEndRec.SIZE
                            t0 *= t1
                            addr @t1, streams_pool
                            t0 += t1
                            a0:32 = mem32[t0 + ipc.StreamEndRec.head]
                            a1:32 = mem32[t0 + ipc.StreamEndRec.tail]
                            a0 -= a1
                            a1:32 = mem32[t0 + ipc.StreamEndRec.cap_bytes]
                            if a0 <u a1 then
                                a2 |= ipc.SIG_WRITABLE
                            end
                            a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                            a1 = a0
                            t1 = ipc.STREAM_SHUT_WR | ipc.STREAM_ABORT
                            a1 &= t1
                            if a1 ~= 0 then
                                t1 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE
                                a2 |= t1
                            end
                        end
                    end
                end

                if a2 ~= 0 then
                    a0 := tk
                    a1 := tidx
                    invoke core_port_notify_ipc_locked
                end
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                addr @a0, ipc_lock
                a1 = mem64[stack + frame.ipc_s]
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            .rel_core:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 = 0
                r1 = mem64[stack + frame.res]
            end
            ret
        end

    // core_sys_port_timer(arg0=port_h, arg1=deadline_ns, arg2=user_key, arg3=flags, cpu) -> (ret0=req_id, ret1=err)
    // Reserves 1 CQ credit upfront (returns ERR_AGAIN if Port saturated!), allocates unique req_id.
    align 4
    contract core_sys_port_timer
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_sys_port_timer:
        do
            let in_ph @ abi.arg0, in_dl @ abi.arg1, in_key @ abi.arg2, in_flg @ abi.arg3
            let ph @ abi.s0, dline @ abi.s1, key @ abi.s2, pt_i @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(req_s: u64, res: u64, now_s: u64, ev: u8[64]), align 16
                ph = in_ph
                dline = in_dl
                key = in_key
                t0 = 0
                mem64[stack + frame.req_s] = t0

                invoke timer.timer_now_ns
                mem64[stack + frame.now_s] = r0

                invoke core_cur_proc_idx
                a3 := r0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                // Reload caller proc idx cleanly
                invoke core_cur_proc_idx
                a0 := r0
                a1 := ph
                a2 = typ.OBJ_PORT
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                pt_i := r0
                mem64[stack + frame.res] = r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end

                // Acquire ipc_lock(5): check CQ headroom (queued + reserved < cap) & arm or immediately fire!
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                a0 := pt_i
                a1 = 1
                invoke core_port_cq_check_ipc_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_ipc
                end
                t0 = pt_i
                t0 <<= 6
                addr @t1, ports_pool
                t0 += t1

                // Allocate unique nonzero req_id on this Port
                a2 = mem64[t0 + ipc.PortObj.next_req_id]
                a3 = a2
                a3 += 1
                if a3 == 0 then
                    a3 = 1
                end
                mem64[t0 + ipc.PortObj.next_req_id] = a3
                mem64[stack + frame.req_s] = a2

                // If deadline already elapsed, emit PORT_EV_TIMER immediately (no timer slot needed)!
                a3 = mem64[stack + frame.now_s]
                if a3 >=u dline then
                    addr_stack @a1, frame.ev
                    a0 = 0
                    t1 = 0
                    while a0 <u 64 do
                        mem64[a1 + a0] = t1
                        a0 += 8
                    end
                    mem64[a1 + ipc.PortEvent.user_key] = key
                    mem64[a1 + ipc.PortEvent.req_id] = a2
                    t1 = ipc.PORT_EV_TIMER
                    mem16[a1 + ipc.PortEvent.kind] = t1
                    mem64[a1 + ipc.PortEvent.result0] = a3
                    a0 := pt_i
                    a2 = 0                              // direct push (didn't increment cq_reserved)
                    invoke core_port_push_ev_ipc_locked
                    a0 := pt_i
                    invoke core_port_wake_waiters_ipc_locked
                    t0 = err.OK
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end

                // Reserve 1 CQ credit & allocate PortTimerRec slot
                a0 = 0
                while a0 <u ipc.MAX_PORT_TIMERS do
                    a1 = a0
                    movi @a3, ipc.PortTimerRec.SIZE
                    a1 *= a3
                    addr @a3, timers_pool
                    a1 += a3
                    a3:32 = mem32[a1 + ipc.PortTimerRec.in_use]
                    if a3:32 == 0 then
                        goto .got_tmr
                    end
                    a0 += 1
                end
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                t0 = 0
                mem64[stack + frame.req_s] = t0
                goto .rel_ipc

            .got_tmr:
                a3:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                a3:32 += 1
                mem32[t0 + ipc.PortObj.cq_reserved] = a3:32

                mem32[a1 + ipc.PortTimerRec.port_idx] = pt_i:32
                mem64[a1 + ipc.PortTimerRec.req_id] = a2
                mem64[a1 + ipc.PortTimerRec.user_key] = key
                mem64[a1 + ipc.PortTimerRec.deadline_ns] = dline
                a3 = 1
                mem32[a1 + ipc.PortTimerRec.in_use] = a3:32
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                r0 = mem64[stack + frame.req_s]
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_port_cancel(arg0=port_h, arg1=req_id, arg2=flags, cpu) -> (ret0=0, ret1=OK or ERR_NOT_FOUND)
    // Races cleanly under ipc_lock(5) with core_ipc_poll_timers -> guarantees EXACTLY ONE terminal PortEvent (B4 #2)!
    align 4
    contract core_sys_port_cancel
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_sys_port_cancel:
        do
            let in_ph @ abi.arg0, in_req @ abi.arg1, in_flg @ abi.arg2
            let ph @ abi.s0, req @ abi.s1, pt_i @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_req == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[64]), align 16
                ph = in_ph
                req = in_req

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := ph
                a2 = typ.OBJ_PORT
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                pt_i := r0
                res := r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                res = err.ERR_NOT_FOUND
                a0 = 0
                while a0 <u ipc.MAX_PORT_TIMERS do
                    t0 = a0
                    movi @t1, ipc.PortTimerRec.SIZE
                    t0 *= t1
                    addr @t1, timers_pool
                    t0 += t1
                    t1:32 = mem32[t0 + ipc.PortTimerRec.in_use]
                    if t1:32 == 1 then
                        t1:32 = mem32[t0 + ipc.PortTimerRec.port_idx]
                        if t1:32 == pt_i:32 then
                            t1 = mem64[t0 + ipc.PortTimerRec.req_id]
                            if t1 == req then
                                // Cancel won! Claim timer & push single ERR_CANCELED PortEvent consuming its credit!
                                t1 = 0
                                mem32[t0 + ipc.PortTimerRec.in_use] = t1:32

                                addr_stack @a1, frame.ev
                                a2 = 0
                                while a2 <u 64 do
                                    mem64[a1 + a2] = t1
                                    a2 += 8
                                end
                                t1 = mem64[t0 + ipc.PortTimerRec.user_key]
                                mem64[a1 + ipc.PortEvent.user_key] = t1
                                mem64[a1 + ipc.PortEvent.req_id] = req
                                t1 = ipc.PORT_EV_TIMER
                                mem16[a1 + ipc.PortEvent.kind] = t1
                                t1 = err.ERR_CANCELED
                                mem32[a1 + ipc.PortEvent.status] = t1:32

                                a0 := pt_i
                                a2 = 1                  // consume pre-reserved credit!
                                invoke core_port_push_ev_ipc_locked
                                a0 := pt_i
                                invoke core_port_wake_waiters_ipc_locked
                                res = err.OK
                                goto .rel_ipc
                            end
                        end
                    end
                    a0 += 1
                end

            .rel_ipc:
                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                if res == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 := res
            .done:
            end
            ret
        end

    // core_sys_port_ring_attach(arg0=port_h, arg1=sq_vmo_h, arg2=cq_vmo_h, arg3=flags, cpu) -> (ret0=0, ret1=err)
    // Spec 05 §5.2: Attaches hardened 1-page (32-entry) SPSC SQ/CQ VmObj rings to Port; snapshots geometry privately!
    align 4
    contract core_sys_port_ring_attach
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    core_sys_port_ring_attach:
        do
            let in_ph @ abi.arg0, in_sqh @ abi.arg1, in_cqh @ abi.arg2, in_flg @ abi.arg3
            let pidx @ abi.s0, pt_i @ abi.s1, sq_i @ abi.s2, cq_i @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ph: u64, sqh: u64, cqh: u64, c_irq: u64, i_irq: u64, sq_va: u64, cq_va: u64), align 16
                mem64[stack + frame.ph] = in_ph
                mem64[stack + frame.sqh] = in_sqh
                mem64[stack + frame.cqh] = in_cqh

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                mem64[stack + frame.c_irq] = r0

                invoke core_cur_proc_idx
                pidx := r0

                // 1. Resolve port_h (RIGHT_CONTROL), sq_vmo_h (R|W), cq_vmo_h (R|W)
                a0 := pidx
                a1 = mem64[stack + frame.ph]
                a2 = typ.OBJ_PORT
                movi @a3, typ.RIGHT_CONTROL
                invoke core_handle_resolve_locked
                pt_i := r0
                res := r1
                if res ~= err.OK then
                    goto .rel_core
                end
                a0 := pidx
                a1 = mem64[stack + frame.sqh]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_READ | typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                sq_i := r0
                res := r1
                if res ~= err.OK then
                    goto .rel_core
                end
                a0 := pidx
                a1 = mem64[stack + frame.cqh]
                a2 = typ.OBJ_VMOBJ
                a3 = typ.RIGHT_READ | typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                cq_i := r0
                res := r1
                if res ~= err.OK then
                    goto .rel_core
                end
                if sq_i == cq_i then
                    res = err.ERR_INVAL
                    goto .rel_core
                end

                // 2. Validate both VmObjs: anon, >= 4096 B, unsealed, not already ring-pinned!
                a0 = 0
                while a0 <u 2 do
                    if a0 == 0 then
                        t0 = sq_i
                    else
                        t0 = cq_i
                    end
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    a1 = mem16[t0 + st.VmObjRec.kind]
                    if a1 ~= mm.VMO_KIND_ANON then
                        res = err.ERR_INVAL
                        goto .rel_core
                    end
                    a1 = mem64[t0 + st.VmObjRec.page_count]
                    if a1 == 0 then
                        res = err.ERR_INVAL
                        goto .rel_core
                    end
                    a1 = mem16[t0 + st.VmObjRec.flags]
                    a2 = a1
                    a2 &= mm.VMO_F_SEALED_EXEC
                    if a2 ~= 0 then
                        res = err.ERR_INVAL
                        goto .rel_core
                    end
                    a2 = a1
                    a2 &= mm.VMO_F_RING_PINNED
                    if a2 ~= 0 then
                        res = err.ERR_BUSY
                        goto .rel_core
                    end
                    a1 = mem64[t0 + st.VmObjRec.pages_pa_va]
                    a1 = mem64[a1]                      // page 0 PA
                    movi @t1, typ.GROUDON_HHDM_BASE
                    a1 += t1
                    if a0 == 0 then
                        mem64[stack + frame.sq_va] = a1
                    else
                        mem64[stack + frame.cq_va] = a1
                    end
                    a0 += 1
                end

                // 3. Acquire ipc_lock(5): check Port clean (unattached, cap==32, empty CQ, 0 reserved, 0 binds, 0 waiters)
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                mem64[stack + frame.i_irq] = r0

                t0 = pt_i
                t0 <<= 6
                addr @t1, port_rings_pool
                a3 = t0
                a3 += t1                                // a3 = &port_rings_pool[pt_i]
                addr @t1, ports_pool
                t0 += t1                                // t0 = &ports_pool[pt_i]

                a0:32 = mem32[a3 + PortRingState.attached]
                if a0:32 ~= 0 then
                    res = err.ERR_BUSY
                    goto .rel_ipc
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_cap]
                if a0:32 ~= ipc.PORT_RING_CAP then
                    res = err.ERR_INVAL
                    goto .rel_ipc
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                if a0:32 ~= a1:32 then
                    res = err.ERR_BUSY
                    goto .rel_ipc
                end
                a0:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                if a0:32 ~= 0 then
                    res = err.ERR_BUSY
                    goto .rel_ipc
                end
                // Reject if any active PortBindRec targets this Port
                a0 = 0
                while a0 <u ipc.MAX_PORT_BINDS do
                    a1 = a0
                    movi @a2, ipc.PortBindRec.SIZE
                    a1 *= a2
                    addr @a2, binds_pool
                    a1 += a2
                    a2:32 = mem32[a1 + ipc.PortBindRec.in_use]
                    if a2:32 ~= 0 then
                        a2:32 = mem32[a1 + ipc.PortBindRec.port_idx]
                        if a2:32 == pt_i:32 then
                            res = err.ERR_BUSY
                            goto .rel_ipc
                        end
                    end
                    a0 += 1
                end
                // Reject if any thread is parked on this Port
                a0 = 1
                a2 = pt_i
                a2 += 1
                while a0 <u st.MAX_THREADS do
                    a1 = a0
                    movi @t1, st.ThreadObj.SIZE
                    a1 *= t1
                    addr @t1, threads_pool
                    a1 += t1
                    t1:32 = mem32[a1 + st.ThreadObj.port_wait_idx]
                    if t1:32 == a2:32 then
                        res = err.ERR_BUSY
                        goto .rel_ipc
                    end
                    a0 += 1
                end

                // 4. Commit: pin both VmObjs (kernel-writer lease blocks vmobj_seal_exec & double-attach!)
                a0 = 0
                while a0 <u 2 do
                    if a0 == 0 then
                        t0 = sq_i
                        a1 = mem64[stack + frame.sq_va]
                    else
                        t0 = cq_i
                        a1 = mem64[stack + frame.cq_va]
                    end
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    a2 = mem16[t0 + st.VmObjRec.flags]
                    a2 |= mm.VMO_F_RING_PINNED
                    mem16[t0 + st.VmObjRec.flags] = a2
                    a2:32 = mem32[t0 + st.VmObjRec.write_maps]
                    a2:32 += 1
                    mem32[t0 + st.VmObjRec.write_maps] = a2:32
                    a2:32 = mem32[t0 + st.VmObjRec.ref_count]
                    a2:32 += 1
                    mem32[t0 + st.VmObjRec.ref_count] = a2:32

                    // Zero & initialize 128-byte PortRingHeader in page 0
                    a2 = 0
                    t1 = 0
                    while a2 <u ipc.PortRingHeader.SIZE do
                        mem64[a1 + a2] = t1
                        a2 += 8
                    end
                    t1 = ipc.PORT_RING_MASK
                    mem32[a1 + ipc.PortRingHeader.ring_mask] = t1:32
                    t1 = 64
                    mem32[a1 + ipc.PortRingHeader.entry_size] = t1:32
                    movi @t1, ipc.PORT_RING_MAGIC
                    mem32[a1 + ipc.PortRingHeader.magic] = t1:32
                    t1 = ipc.PORT_RING_VERSION
                    mem32[a1 + ipc.PortRingHeader.version] = t1:32
                    a0 += 1
                end

                // Snapshot immutable geometry & monotonic ProcObj.id into kernel-private PortRingState!
                a0 = 0
                t1 = 0
                while a0 <u PortRingState.SIZE do
                    mem64[a3 + a0] = t1
                    a0 += 8
                end
                t1 = 1
                mem32[a3 + PortRingState.attached] = t1:32
                t0 = pidx
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                t1 = mem64[t0 + st.ProcObj.id]
                mem64[a3 + PortRingState.sq_owner_proc_id] = t1
                t1 = ipc.PORT_RING_CAP
                mem16[a3 + PortRingState.sq_cap] = t1
                mem16[a3 + PortRingState.cq_cap] = t1
                t1 = ipc.PORT_RING_MASK
                mem16[a3 + PortRingState.sq_mask] = t1
                mem16[a3 + PortRingState.cq_mask] = t1
                mem32[a3 + PortRingState.sq_vmo_idx] = sq_i:32
                mem32[a3 + PortRingState.cq_vmo_idx] = cq_i:32
                t1 = mem64[stack + frame.sq_va]
                mem64[a3 + PortRingState.sq_page0_va] = t1
                t1 = mem64[stack + frame.cq_va]
                mem64[a3 + PortRingState.cq_page0_va] = t1
                res = err.OK

            .rel_ipc:
                addr @a0, ipc_lock
                a1 = mem64[stack + frame.i_irq]
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

            .rel_core:
                addr @a0, core_lock
                a1 = mem64[stack + frame.c_irq]
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 = 0
                r1 := res
            end
            ret
        end

    // core_sys_port_wait(arg0=port_h, arg1=out_ptr, arg2=max_events, arg3=deadline_ns, cpu) -> (ret0=drained, ret1=err)
    // Race-free blocking predicate loop; drains up to max_events safely via 64B stack buffer (zero lost events on ERR_FAULT!).
    align 4
if_arch aarch64
    contract core_sys_port_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 768
        stack_net 0
    end
elseif_arch x86
    contract core_sys_port_wait
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 768
        stack_net 0
    end
end
    core_sys_port_wait:
        do
            let in_ph @ abi.arg0, in_out @ abi.arg1, in_max @ abi.arg2, in_dl @ abi.arg3
            let out_va @ abi.s0, max_ev @ abi.s1, dline @ abi.s2, pt_i @ abi.s3, drained @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ph_s: u64, saved: u64, s_irq: u64, res: u64, slot_s: u64, ev: u8[64]), align 16
                mem64[stack + frame.ph_s] = in_ph
                out_va = in_out
                max_ev = in_max
                if max_ev >u ipc.PORT_MAX_CQ then
                    max_ev = ipc.PORT_MAX_CQ
                end
                dline = in_dl
                drained = 0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 = mem64[stack + frame.ph_s]
                a2 = typ.OBJ_PORT
                a3 = typ.RIGHT_WAIT
                invoke core_handle_resolve_locked
                pt_i := r0
                mem64[stack + frame.res] = r1

                addr @a0, core_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end

            .pw_loop:
                // Poll any elapsed timers & device RX queues before checking CQ!
                invoke timer.timer_now_ns
                a0 := r0
                invoke core_ipc_poll_timers
                invoke core_call_dev_poll

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                mem64[stack + frame.saved] = r0

                // Single Active Drain Mode check (Spec 05 §5.2): attached CQ ring vs copy-mode!
                t0 = pt_i
                t0 <<= 6
                addr @t1, port_rings_pool
                t0 += t1
                a0:32 = mem32[t0 + PortRingState.attached]
                if a0:32 ~= 0 then
                    if out_va ~= 0 then
                        t0 = err.ERR_BUSY
                        goto .pw_err_rel
                    end
                    if max_ev ~= 0 then
                        t0 = err.ERR_INVAL
                        goto .pw_err_rel
                    end
                    t1 = mem64[t0 + PortRingState.cq_page0_va]
                    a0:32 = mem32[t1 + ipc.PortRingHeader.tail]
                    if_arch aarch64
                        dmb ishld
                    elseif_arch x86
                        lfence
                    end
                    mem64[stack + frame.slot_s] = a0    // save user_cq_tail
                    a1:32 = mem32[t0 + PortRingState.seen_cq_tail]
                    a2:32 = mem32[t0 + PortRingState.cq_head]
                    invoke rmath.ring_validate_cq_tail
                    if r1 ~= err.OK then
                        t0 = err.ERR_INVAL
                        goto .pw_err_rel
                    end
                    mem64[stack + frame.res] = r0       // save avail BEFORE overwriting a0 (x0 on arm64!)
                    t0 = pt_i
                    t0 <<= 6
                    addr @t1, port_rings_pool
                    t0 += t1
                    a0 = mem64[stack + frame.slot_s]
                    mem32[t0 + PortRingState.seen_cq_tail] = a0:32
                    t0 = mem64[stack + frame.res]
                    if t0 ~= 0 then
                        addr @a0, ipc_lock
                        a1 = mem64[stack + frame.saved]
                        a2 = lt.LOCK_RANK_PORT
                        invoke lck.lock_release
                        r0 = mem64[stack + frame.res]
                        r1 = err.OK
                        goto .done
                    end
                    goto .pw_empty_check
                end
                if out_va == 0 then
                    t0 = err.ERR_INVAL
                    goto .pw_err_rel
                end
                if max_ev == 0 then
                    t0 = err.ERR_INVAL
                .pw_err_rel:
                    mem64[stack + frame.res] = t0
                    addr @a0, ipc_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_PORT
                    invoke lck.lock_release
                    r0 = 0
                    r1 = mem64[stack + frame.res]
                    goto .done
                end

                t0 = pt_i
                t0 <<= 6
                addr @t1, ports_pool
                t0 += t1
                a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                if a0:32 ~= a1:32 then
                    // Snapshot head event into 64B stack local, copy to user BEFORE consuming!
                    a2:32 = mem32[t0 + ipc.PortObj.cq_cap]
                    if_arch x86
                        mov eax, @a1:32
                        mov r9d, @a2:32
                        xor edx, edx
                        div r9d
                        mov @a1:32, edx
                    elseif_arch aarch64
                        udiv @t1:32, @a1:32, @a2:32
                        msub @a1:32, @t1:32, @a2:32, @a1:32
                    end
                    mem64[stack + frame.slot_s] = a1
                    a1 <<= 6
                    a2 = mem64[t0 + ipc.PortObj.cq_va]
                    a2 += a1                            // src = &cq[slot]
                    addr_stack @a0, frame.ev
                    a3 = 0
                    while a3 <u 64 do
                        t1 = mem64[a2 + a3]
                        mem64[a0 + a3] = t1
                        a3 += 8
                    end

                    // Release ipc_lock while copying to user (copy_to_user can fault!)
                    addr @a0, ipc_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_PORT
                    invoke lck.lock_release

                    a0 = drained
                    a0 <<= 6
                    a0 += out_va
                    addr_stack @a1, frame.ev
                    a2 = 64
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        if drained ~= 0 then
                            r0 := drained
                            r1 = err.OK
                        else
                            r0 = 0
                            r1 := r0
                            r1 = err.ERR_FAULT
                        end
                        goto .done
                    end

                    // Copyout succeeded -> commit pop & restore persistent binding reservation if PORT_EV_READY!
                    addr @a0, ipc_lock
                    a1 = lt.LOCK_RANK_PORT
                    invoke lck.lock_take
                    mem64[stack + frame.saved] = r0

                    t0 = pt_i
                    t0 <<= 6
                    addr @t1, ports_pool
                    t0 += t1
                    a0:32 = mem32[t0 + ipc.PortObj.cq_head]
                    a1:32 = mem32[t0 + ipc.PortObj.cq_tail]
                    if a0:32 ~= a1:32 then
                        addr_stack @a2, frame.ev
                        a3 = mem16[a2 + ipc.PortEvent.kind]
                        if a3 == ipc.PORT_EV_READY then
                            // SMP race guard: if another CPU coalesced new signals while ipc_lock was released, keep queued!
                            a3 = mem64[stack + frame.slot_s]
                            a3 <<= 6
                            t1 = mem64[t0 + ipc.PortObj.cq_va]
                            t1 += a3
                            a3 = mem64[t1 + ipc.PortEvent.result0]
                            a2 = mem64[a2 + ipc.PortEvent.result0]
                            if a3 ~= a2 then
                                goto .ev_popped
                            end
                            a1:32 += 1
                            mem32[t0 + ipc.PortObj.cq_tail] = a1:32
                            a0 = 0
                            while a0 <u ipc.MAX_PORT_BINDS do
                                a2 = a0
                                movi @a3, ipc.PortBindRec.SIZE
                                a2 *= a3
                                addr @a3, binds_pool
                                a2 += a3
                                a3:32 = mem32[a2 + ipc.PortBindRec.in_use]
                                if a3:32 ~= 0 then
                                    a3:32 = mem32[a2 + ipc.PortBindRec.enqueued]
                                    if a3:32 ~= 0 then
                                        a3:32 = mem32[a2 + ipc.PortBindRec.port_idx]
                                        if a3:32 == pt_i:32 then
                                            a3:32 = mem32[a2 + ipc.PortBindRec.cq_slot_idx]
                                            t1 = mem64[stack + frame.slot_s]
                                            if a3:32 == t1:32 then
                                                t1 = 0
                                                mem32[a2 + ipc.PortBindRec.enqueued] = t1:32
                                                t1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                                                t1:32 += 1
                                                mem32[t0 + ipc.PortObj.cq_reserved] = t1:32
                                                goto .ev_popped
                                            end
                                        end
                                    end
                                end
                                a0 += 1
                            end
                        else
                            a1:32 += 1
                            mem32[t0 + ipc.PortObj.cq_tail] = a1:32
                        end
                    end
                .ev_popped:
                    addr @a0, ipc_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_PORT
                    invoke lck.lock_release

                    drained += 1
                    if drained <u max_ev then
                        goto .pw_loop
                    end
                    r0 := drained
                    r1 = err.OK
                    goto .done
                end

                // CQ empty: if we already drained >= 1 event, return immediately!
            .pw_empty_check:
                if drained ~= 0 then
                    addr @a0, ipc_lock
                    a1 = mem64[stack + frame.saved]
                    a2 = lt.LOCK_RANK_PORT
                    invoke lck.lock_release
                    r0 := drained
                    r1 = err.OK
                    goto .done
                end

                // Check deadline expiry (deadline_ns == 0 -> infinite)
                if dline ~= 0 then
                    invoke timer.timer_now_ns
                    if r0 >=u dline then
                        addr @a0, ipc_lock
                        a1 = mem64[stack + frame.saved]
                        a2 = lt.LOCK_RANK_PORT
                        invoke lck.lock_release
                        r0 = 0
                        r1 = err.ERR_TIMED_OUT
                        goto .done
                    end
                end

                // Atomically park current thread on port_idx under ipc_lock(5) -> sched_lock(7) (zero lost wakeups!)
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.s_irq] = r0

                t0:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                addr @t1, cpu_cur_tid
                t0:32 = mem32[t1 + t0 * 4]
                movi @t1, st.ThreadObj.SIZE
                t0 *= t1
                addr @t1, threads_pool
                t0 += t1
                t1 = pt_i
                t1 += 1
                mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                mem64[t0 + st.ThreadObj.wake_deadline] = dline
                t1 = st.THREAD_BLOCKED
                mem32[t0 + st.ThreadObj.state] = t1:32

                addr @a0, sched_lock
                a1 = mem64[stack + frame.s_irq]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                addr @a0, ipc_lock
                a1 = mem64[stack + frame.saved]
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                invoke core_sched_resched
                goto .pw_loop
            .done:
            end
            ret
        end

    // ---- ChannelEnd Syscalls (0x40..0x42): Atomic Move-on-Enqueue & ERR_RANGE Preserve ----

    // core_sys_chan_create(arg0=job_h, arg1=max_msgs, arg2=flags, arg3=out_ends_ptr, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_chan_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_sys_chan_create:
        do
            let in_jh @ abi.arg0, in_max @ abi.arg1, in_flg @ abi.arg2, in_out @ abi.arg3
            let jh @ abi.s0, maxm @ abi.s1, out_va @ abi.s2, pidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_max == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_max >u ipc.CHAN_MAX_DEPTH then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(jidx: u64, ord: u64, pa0: u64, pa1: u64, e0: u64, h0: u64, h1: u64, res: u64, pair_h: u8[16]), align 16
                jh = in_jh
                maxm = in_max
                out_va = in_out
                invoke core_cur_proc_idx
                pidx := r0

                // Compute smallest buddy order holding max_msgs * ChanMsgSlot.SIZE (96B)
                a0 = maxm
                movi @t0, ipc.ChanMsgSlot.SIZE
                a0 *= t0
                a1 = 0
                t0 = typ.PAGE_SIZE
                while t0 <u a0 do
                    a1 += 1
                    t0 <<= 1
                end
                mem64[stack + frame.ord] = a1

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := jh
                a2 = typ.OBJ_JOB
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                mem64[stack + frame.jidx] = r0

                // Charge 2 * (4 KiB << ord) bytes to Job & allocate both slot rings (allow_reserve = 0!)
                a0 := r0
                a1 = typ.PAGE_SIZE
                t0 = mem64[stack + frame.ord]
                if_arch x86
                    mov rcx, @t0
                    shl @a1, cl
                elseif_arch aarch64
                    lsl @a1, @a1, @t0
                end
                a1 <<= 1
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_core
                end

                a0 = mem64[stack + frame.ord]
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .err_uncharge
                end
                mem64[stack + frame.pa0] = r0

                a0 = mem64[stack + frame.ord]
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.pa0]
                    a1 = mem64[stack + frame.ord]
                    invoke pmm.pmm_free_order
                    goto .err_uncharge
                end
                mem64[stack + frame.pa1] = r0

                // Allocate ChannelEnd pair under ipc_lock(5)
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                t1 := r0

                a0 = 0
                while a0 <u ipc.MAX_CHAN_PAIRS do
                    t0 = a0
                    t0 <<= 1                            // end0 = pair * 2
                    movi @a1, ipc.ChanEndRec.SIZE
                    t0 *= a1
                    addr @a1, chans_pool
                    t0 += a1
                    a2:32 = mem32[t0 + ipc.ChanEndRec.in_use]
                    if a2:32 == 0 then
                        goto .got_cp
                    end
                    a0 += 1
                end
                addr @a0, ipc_lock
                a1 := t1
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                a0 = mem64[stack + frame.pa0]
                a1 = mem64[stack + frame.ord]
                invoke pmm.pmm_free_order
                a0 = mem64[stack + frame.pa1]
                a1 = mem64[stack + frame.ord]
                invoke pmm.pmm_free_order
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .err_uncharge_keep

            .got_cp:
                a0 <<= 1
                mem64[stack + frame.e0] = a0
                // Init end0 at t0, end1 at t0 + ChanEndRec.SIZE
                a2 = mem64[stack + frame.jidx]
                a3 = 1
                mem32[t0 + ipc.ChanEndRec.owner_job_idx] = a2:32
                mem32[t0 + ipc.ChanEndRec.in_use] = a3:32
                mem32[t0 + ipc.ChanEndRec.ref_count] = a3:32
                mem32[t0 + ipc.ChanEndRec.max_msgs] = maxm:32
                a3 = 0
                mem32[t0 + ipc.ChanEndRec.head] = a3:32
                mem32[t0 + ipc.ChanEndRec.tail] = a3:32
                mem32[t0 + ipc.ChanEndRec.peer_closed] = a3:32
                a3 = mem64[stack + frame.ord]
                mem32[t0 + ipc.ChanEndRec.slots_order] = a3:32
                movi @a3, typ.GROUDON_HHDM_BASE
                a1 = mem64[stack + frame.pa0]
                a3 += a1
                mem64[t0 + ipc.ChanEndRec.slots_va] = a3

                t0 += ipc.ChanEndRec.SIZE
                a3 = 1
                mem32[t0 + ipc.ChanEndRec.owner_job_idx] = a2:32
                mem32[t0 + ipc.ChanEndRec.in_use] = a3:32
                mem32[t0 + ipc.ChanEndRec.ref_count] = a3:32
                mem32[t0 + ipc.ChanEndRec.max_msgs] = maxm:32
                a3 = 0
                mem32[t0 + ipc.ChanEndRec.head] = a3:32
                mem32[t0 + ipc.ChanEndRec.tail] = a3:32
                mem32[t0 + ipc.ChanEndRec.peer_closed] = a3:32
                a3 = mem64[stack + frame.ord]
                mem32[t0 + ipc.ChanEndRec.slots_order] = a3:32
                movi @a3, typ.GROUDON_HHDM_BASE
                a1 = mem64[stack + frame.pa1]
                a3 += a1
                mem64[t0 + ipc.ChanEndRec.slots_va] = a3

                addr @a0, ipc_lock
                a1 := t1
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                // Allocate 2 handles in caller's Proc
                a0 := pidx
                a1 = typ.OBJ_CHANNEL_END
                a2 = mem64[stack + frame.e0]
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                mem64[stack + frame.h0] = r0

                a0 := pidx
                a1 = typ.OBJ_CHANNEL_END
                a2 = mem64[stack + frame.e0]
                a2 += 1
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                mem64[stack + frame.h1] = r0

                addr_stack @a1, frame.pair_h
                t0 = mem64[stack + frame.h0]
                mem64[a1 + 0] = t0
                t0 = mem64[stack + frame.h1]
                mem64[a1 + 8] = t0
                t0 = err.OK
                mem64[stack + frame.res] = t0
                goto .rel_core

            .err_uncharge:
                t0 = err.ERR_OOM
                mem64[stack + frame.res] = t0
            .err_uncharge_keep:
                a0 = mem64[stack + frame.jidx]
                a1 = typ.PAGE_SIZE
                t0 = mem64[stack + frame.ord]
                if_arch x86
                    mov rcx, @t0
                    shl @a1, cl
                elseif_arch aarch64
                    lsl @a1, @a1, @t0
                end
                a1 <<= 1
                invoke core_job_uncharge_locked

            .rel_core:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end
                a0 := out_va
                addr_stack @a1, frame.pair_h
                a2 = 16
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_chan_send(arg0=chan_h, arg1=msg_desc_ptr, cpu) -> (ret0=0, ret1=err)
    // Atomic move-on-enqueue: requires GRANT_MOVE, unique source slots, RIGHT_TRANSFER, no rights amplification.
    // ERR_AGAIN / ERR_FAULT / ERR_INVAL / ERR_PEER_CLOSED leaves EVERY sender handle intact!
    align 4
    contract core_sys_chan_send
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 768
        stack_net 0
    end
    core_sys_chan_send:
        do
            let in_ch @ abi.arg0, in_desc @ abi.arg1
            let ch_h @ abi.s0, pidx @ abi.s1, peer_i @ abi.s2, saved @ abi.s3, data_pa @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(desc: u8[32], grants: u8[192], ipc_s: u64, res: u64, blen: u64, hlen: u64, hmeta: u8[64]), align 16
                ch_h = in_ch
                data_pa = 0
                invoke core_cur_proc_idx
                pidx := r0

                // Snapshot 32B ChanMsgDesc
                addr_stack @a0, frame.desc
                a1 := in_desc
                a2 = ipc.ChanMsgDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr_stack @t0, frame.desc
                t1:32 = mem32[t0 + ipc.ChanMsgDesc.flags]
                if t1:32 ~= 0 then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                a0:32 = mem32[t0 + ipc.ChanMsgDesc.bytes_len]
                a1:32 = mem32[t0 + ipc.ChanMsgDesc.handles_len]
                movi @t1, ipc.CHAN_MAX_MSG_BYTES
                if a0 >u t1 then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                if a1 >u ipc.CHAN_MAX_MSG_HANDLES then
                    r0 = 0
                    r1 = err.ERR_RANGE
                    goto .done
                end
                mem64[stack + frame.blen] = a0
                mem64[stack + frame.hlen] = a1

                // Snapshot HandleGrant[hlen] into stack local (zero shared scratch!)
                if a1 ~= 0 then
                    a2 = a1
                    movi @t1, st.HandleGrant.SIZE
                    a2 *= t1
                    a1 = mem64[t0 + ipc.ChanMsgDesc.handles_ptr]
                    addr_stack @a0, frame.grants
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                end

                // Pre-allocate payload page & copy user bytes BEFORE acquiring locks (zero lock hold across copy_from_user!)
                a0 = mem64[stack + frame.blen]
                if a0 ~= 0 then
                    a0 = 0
                    invoke pmm.pmm_alloc_zero_page
                    if r1 ~= err.OK then
                        r0 = 0
                        r1 = err.ERR_OOM
                        goto .done
                    end
                    data_pa := r0
                    movi @a0, typ.GROUDON_HHDM_BASE
                    a0 += data_pa
                    addr_stack @t0, frame.desc
                    a1 = mem64[t0 + ipc.ChanMsgDesc.bytes_ptr]
                    a2 = mem64[stack + frame.blen]
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        a0 := data_pa
                        a1 = 0
                        invoke pmm.pmm_free_order
                        r0 = 0
                        r1 = err.ERR_FAULT
                        goto .done
                    end
                end

                // Acquire core_lock(1) -> ipc_lock(5) for atomic validate + move + enqueue!
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ch_h
                a2 = typ.OBJ_CHANNEL_END
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core_err
                end
                peer_i = r0
                if_arch x86
                    xor @peer_i, 1
                elseif_arch aarch64
                    eor @peer_i, @peer_i, 1
                end

                // Pass 1: Validate EVERY HandleGrant (GRANT_MOVE required, unique slots, RIGHT_TRANSFER, no amplification!)
                a0 = 0
                t1 = mem64[stack + frame.hlen]
                while a0 <u t1 do
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    t0:32 = mem32[a2 + st.HandleGrant.flags]
                    if t0:32 ~= st.GRANT_MOVE then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res] = t0
                        goto .rel_core_err
                    end
                    // Check duplicate src_handle against earlier entries 0..a0-1
                    mem64[stack + frame.res] = a0
                    a3 = 0
                    while a3 <u a0 do
                        addr_stack @t0, frame.grants
                        a1 = a3
                        movi @t1, st.HandleGrant.SIZE
                        a1 *= t1
                        t0 += a1
                        t0 = mem64[t0 + st.HandleGrant.src_handle]
                        t1 = mem64[a2 + st.HandleGrant.src_handle]
                        t0 &= 0xffff
                        t1 &= 0xffff
                        if t0 == t1 then
                            t0 = err.ERR_INVAL
                            mem64[stack + frame.res] = t0
                            goto .rel_core_err
                        end
                        a3 += 1
                    end
                    a1 = mem64[a2 + st.HandleGrant.src_handle]
                    a0 := pidx
                    a2 = 0
                    a3 = typ.RIGHT_TRANSFER
                    invoke core_handle_resolve_locked
                    if r1 ~= err.OK then
                        mem64[stack + frame.res] = r1
                        goto .rel_core_err
                    end
                    // Inspect slot for kind/idx/rights & check no amplification
                    a0 = mem64[stack + frame.res]
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    a1 = mem64[a2 + st.HandleGrant.src_handle]
                    a1 &= 0xffff
                    a0 := pidx
                    invoke handle_slot_ptr
                    a1 := r0                            // save *HandleEntry out of r0 (arm64 x0 alias!)
                    // Recompute grant ptr
                    a0 = mem64[stack + frame.res]
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    t0:32 = mem32[a1 + st.HandleEntry.rights]
                    t1:32 = mem32[a2 + st.HandleGrant.rights_mask]
                    a3 = t1
                    a3 &= t0
                    if a3 ~= t1 then
                        t0 = err.ERR_INVAL
                        mem64[stack + frame.res] = t0
                        goto .rel_core_err
                    end
                    // Pack h_meta[a0] = obj_kind | (obj_idx << 16) | (rights_mask << 32)
                    a3 = mem16[a1 + st.HandleEntry.obj_kind]
                    t0 = mem16[a1 + st.HandleEntry.obj_idx]
                    t0 <<= 16
                    a3 |= t0
                    t1 <<= 32
                    a3 |= t1
                    addr_stack @t0, frame.hmeta
                    mem64[t0 + a0 * 8] = a3

                    a0 += 1
                    t1 = mem64[stack + frame.hlen]
                end

                // Acquire ipc_lock(5) and verify peer is open & queue has space!
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                mem64[stack + frame.ipc_s] = r0

                t0 = peer_i
                movi @t1, ipc.ChanEndRec.SIZE
                t0 *= t1
                addr @t1, chans_pool
                t0 += t1

                a0:32 = mem32[t0 + ipc.ChanEndRec.ref_count]
                if a0:32 == 0 then
                    t0 = err.ERR_PEER_CLOSED
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc_err
                end
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                a0 -= a1
                a2:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                if a0 >=u a2 then
                    t0 = err.ERR_AGAIN
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc_err
                end

                // Commit! Write ChanMsgSlot into peer.slots_va[(head % max_msgs) * 96]
                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                if_arch x86
                    mov eax, @a0:32
                    mov r9d, @a2:32
                    xor edx, edx
                    div r9d
                    mov @a0:32, edx
                elseif_arch aarch64
                    udiv @t1:32, @a0:32, @a2:32
                    msub @a0:32, @t1:32, @a2:32, @a0:32
                end
                movi @t1, ipc.ChanMsgSlot.SIZE
                a0 *= t1
                a1 = mem64[t0 + ipc.ChanEndRec.slots_va]
                a0 += a1                                // slot_ptr
                a1 = mem64[stack + frame.blen]
                mem32[a0 + ipc.ChanMsgSlot.bytes_len] = a1:32
                a1 = mem64[stack + frame.hlen]
                mem32[a0 + ipc.ChanMsgSlot.handles_len] = a1:32
                mem64[a0 + ipc.ChanMsgSlot.data_pa] = data_pa
                a2 = 0
                a0 += ipc.ChanMsgSlot.h_meta
                while a2 <u a1 do
                    addr_stack @a3, frame.hmeta
                    t1 = mem64[a3 + a2 * 8]
                    mem64[a0 + a2 * 8] = t1
                    a2 += 1
                end
                a1:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 += 1
                mem32[t0 + ipc.ChanEndRec.head] = a1:32
                data_pa = 0                             // ownership transferred to queue!

                // Pass 2: Atomically clear sender handle slots & advance generations (move-on-enqueue!)
                a0 = 0
                t1 = mem64[stack + frame.hlen]
                while a0 <u t1 do
                    addr_stack @a2, frame.grants
                    a3 = a0
                    movi @t0, st.HandleGrant.SIZE
                    a3 *= t0
                    a2 += a3
                    a1 = mem64[a2 + st.HandleGrant.src_handle]
                    a1 &= 0xffff
                    mem64[stack + frame.res] = a0
                    a0 := pidx
                    invoke handle_slot_ptr
                    t0 = 0
                    mem16[r0 + st.HandleEntry.obj_kind] = t0
                    t0:32 = mem32[r0 + st.HandleEntry.gen]
                    movi @t1, 0xffffffff
                    if t0:32 <u t1:32 then
                        t0:32 += 1
                        mem32[r0 + st.HandleEntry.gen] = t0:32
                    end
                    a0 = mem64[stack + frame.res]
                    a0 += 1
                    t1 = mem64[stack + frame.hlen]
                end

                // Notify Ports bound to peer with SIG_READABLE!
                a0 = typ.OBJ_CHANNEL_END
                a1 := peer_i
                a2 = ipc.SIG_READABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc_err:
                addr @a0, ipc_lock
                a1 = mem64[stack + frame.ipc_s]
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            .rel_core_err:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                if data_pa ~= 0 then
                    a0 := data_pa
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                t0 = mem64[stack + frame.res]
                if t0 == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = 0
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_chan_recv(arg0=chan_h, arg1=msg_desc_ptr, cpu) -> (ret0=bytes|(handles<<32), ret1=err)
    // ERR_RANGE / ERR_FAULT leaves head message queued untouched! Drains queued messages before ERR_PEER_CLOSED!
    align 4
    contract core_sys_chan_recv
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 640
        stack_net 0
    end
    core_sys_chan_recv:
        do
            let in_ch @ abi.arg0, in_desc @ abi.arg1
            let ch_h @ abi.s0, pidx @ abi.s1, end_i @ abi.s2, saved @ abi.s3, slot_p @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(desc: u8[32], out_h: u8[64], ipc_s: u64, res: u64, out_v: u64, data_pa: u64, hcnt: u64), align 16
                ch_h = in_ch
                t0 = 0
                mem64[stack + frame.out_v] = t0
                mem64[stack + frame.data_pa] = t0
                invoke core_cur_proc_idx
                pidx := r0

                addr_stack @a0, frame.desc
                a1 := in_desc
                a2 = ipc.ChanMsgDesc.SIZE
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := ch_h
                a2 = typ.OBJ_CHANNEL_END
                a3 = typ.RIGHT_READ
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                end_i := r0

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                mem64[stack + frame.ipc_s] = r0

                t0 = end_i
                movi @t1, ipc.ChanEndRec.SIZE
                t0 *= t1
                addr @t1, chans_pool
                t0 += t1

                a0:32 = mem32[t0 + ipc.ChanEndRec.head]
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                if a0:32 == a1:32 then
                    a2:32 = mem32[t0 + ipc.ChanEndRec.peer_closed]
                    if a2:32 ~= 0 then
                        t1 = err.ERR_PEER_CLOSED
                    else
                        t1 = err.ERR_AGAIN
                    end
                    mem64[stack + frame.res] = t1
                    goto .rel_ipc
                end

                // Inspect head ChanMsgSlot without dequeuing yet!
                a2:32 = mem32[t0 + ipc.ChanEndRec.max_msgs]
                if_arch x86
                    mov eax, @a1:32
                    mov r9d, @a2:32
                    xor edx, edx
                    div r9d
                    mov @a1:32, edx
                elseif_arch aarch64
                    udiv @t1:32, @a1:32, @a2:32
                    msub @a1:32, @t1:32, @a2:32, @a1:32
                end
                movi @t1, ipc.ChanMsgSlot.SIZE
                a1 *= t1
                slot_p = mem64[t0 + ipc.ChanEndRec.slots_va]
                slot_p += a1

                // Capacity check (ERR_RANGE leaves head queued!)
                addr_stack @a2, frame.desc
                a0:32 = mem32[slot_p + ipc.ChanMsgSlot.bytes_len]
                a1:32 = mem32[a2 + ipc.ChanMsgDesc.bytes_len]
                if a0 >u a1 then
                    t1 = err.ERR_RANGE
                    mem64[stack + frame.res] = t1
                    goto .rel_ipc
                end
                a0:32 = mem32[slot_p + ipc.ChanMsgSlot.handles_len]
                a1:32 = mem32[a2 + ipc.ChanMsgDesc.handles_len]
                if a0 >u a1 then
                    t1 = err.ERR_RANGE
                    mem64[stack + frame.res] = t1
                    goto .rel_ipc
                end
                mem64[stack + frame.hcnt] = a0

                // Copy payload bytes to user (on ERR_FAULT, leave head queued!)
                a2 = mem32[slot_p + ipc.ChanMsgSlot.bytes_len]
                if a2 ~= 0 then
                    addr_stack @a3, frame.desc
                    a0 = mem64[a3 + ipc.ChanMsgDesc.bytes_ptr]
                    movi @a1, typ.GROUDON_HHDM_BASE
                    a3 = mem64[slot_p + ipc.ChanMsgSlot.data_pa]
                    a1 += a3
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.res] = r0
                        goto .rel_ipc
                    end
                end

                // Install moved capabilities into receiver's handle table
                a3 = 0
                t1 = mem64[stack + frame.hcnt]
                while a3 <u t1 do
                    t0 = slot_p
                    t0 += ipc.ChanMsgSlot.h_meta
                    t0 = mem64[t0 + a3 * 8]
                    a1 = t0
                    a1 &= 0xffff                        // obj_kind
                    a2 = t0
                    a2 >>= 16
                    a2 &= 0xffff                        // obj_idx
                    t0 >>= 32                           // rights
                    mem64[stack + frame.res] = a3
                    a0 := pidx
                    a3 := t0
                    invoke core_handle_alloc_locked
                    if r1 ~= err.OK then
                        mem64[stack + frame.res] = r1
                        goto .rel_ipc
                    end
                    a3 = mem64[stack + frame.res]
                    addr_stack @t0, frame.out_h
                    mem64[t0 + a3 * 8] = r0
                    a3 += 1
                    t1 = mem64[stack + frame.hcnt]
                end

                // Copy installed handle tokens to user desc.handles_ptr
                a2 = mem64[stack + frame.hcnt]
                if a2 ~= 0 then
                    a2 <<= 3
                    addr_stack @a3, frame.desc
                    a0 = mem64[a3 + ipc.ChanMsgDesc.handles_ptr]
                    addr_stack @a1, frame.out_h
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.res] = r0
                        goto .rel_ipc
                    end
                end

                // Commit dequeue & notify peer with SIG_WRITABLE!
                a0 = mem64[slot_p + ipc.ChanMsgSlot.data_pa]
                mem64[stack + frame.data_pa] = a0
                a0:32 = mem32[slot_p + ipc.ChanMsgSlot.bytes_len]
                a1 = mem64[stack + frame.hcnt]
                a1 <<= 32
                a0 |= a1
                mem64[stack + frame.out_v] = a0

                t0 = end_i
                movi @t1, ipc.ChanEndRec.SIZE
                t0 *= t1
                addr @t1, chans_pool
                t0 += t1
                a1:32 = mem32[t0 + ipc.ChanEndRec.tail]
                a1:32 += 1
                mem32[t0 + ipc.ChanEndRec.tail] = a1:32

                a0 = typ.OBJ_CHANNEL_END
                a1 = end_i
                if_arch x86
                    xor @a1, 1
                elseif_arch aarch64
                    eor @a1, @a1, 1
                end
                a2 = ipc.SIG_WRITABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                addr @a0, ipc_lock
                a1 = mem64[stack + frame.ipc_s]
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            .rel_core:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                a0 = mem64[stack + frame.data_pa]
                if a0 ~= 0 then
                    a1 = 0
                    invoke pmm.pmm_free_order
                end
                t0 = mem64[stack + frame.res]
                if t0 == err.OK then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 = mem64[stack + frame.out_v]
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // ---- ByteStream Syscalls (0x43..0x46): Full-Duplex Bidirectional Rings + Half-Close / Abort ----

    // core_sys_stream_create(arg0=job_h, arg1=cap_bytes, arg2=flags, arg3=out_ends_ptr, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_stream_create
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 384
        stack_net 0
    end
    core_sys_stream_create:
        do
            let in_jh @ abi.arg0, in_cap @ abi.arg1, in_flg @ abi.arg2, in_out @ abi.arg3
            let jh @ abi.s0, cap @ abi.s1, out_va @ abi.s2, pidx @ abi.s3, saved @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if in_cap == 0 then
                movi @in_cap, ipc.STREAM_DEFAULT_CAP
            end
            movi @t0, ipc.STREAM_MIN_CAP
            if in_cap <u t0 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            movi @t0, ipc.STREAM_MAX_CAP
            if in_cap >u t0 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(jidx: u64, ord: u64, rmask: u64, pa0: u64, pa1: u64, e0: u64, h0: u64, h1: u64, res: u64, pair_h: u8[16]), align 16
                jh = in_jh
                cap = in_cap
                out_va = in_out
                invoke core_cur_proc_idx
                pidx := r0

                // Find power-of-two buddy order >= cap (order 0..8 -> 4 KiB..1 MiB)
                a1 = 0
                t0 = typ.PAGE_SIZE
                while t0 <u cap do
                    a1 += 1
                    t0 <<= 1
                end
                mem64[stack + frame.ord] = a1
                t0 -= 1
                mem64[stack + frame.rmask] = t0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := jh
                a2 = typ.OBJ_JOB
                a3 = 0
                invoke core_handle_resolve_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                mem64[stack + frame.jidx] = r0

                // Charge 2 * phys_ring_size to Job & allocate both rings (allow_reserve = 0!)
                a0 := r0
                a1 = mem64[stack + frame.rmask]
                a1 += 1
                a1 <<= 1
                invoke core_job_charge_locked
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_core
                end

                a0 = mem64[stack + frame.ord]
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .err_uncharge
                end
                mem64[stack + frame.pa0] = r0

                a0 = mem64[stack + frame.ord]
                a1 = 0
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    a0 = mem64[stack + frame.pa0]
                    a1 = mem64[stack + frame.ord]
                    invoke pmm.pmm_free_order
                    goto .err_uncharge
                end
                mem64[stack + frame.pa1] = r0

                // Allocate StreamEndRec pair (pair 1..MAX_STREAM_PAIRS-1; pair 0 reserved for early console!)
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                t1 := r0

                a0 = 1
                while a0 <u ipc.MAX_STREAM_PAIRS do
                    t0 = a0
                    t0 <<= 1
                    movi @a1, ipc.StreamEndRec.SIZE
                    t0 *= a1
                    addr @a1, streams_pool
                    t0 += a1
                    a2:32 = mem32[t0 + ipc.StreamEndRec.in_use]
                    if a2:32 == 0 then
                        goto .got_sp
                    end
                    a0 += 1
                end
                addr @a0, ipc_lock
                a1 := t1
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                a0 = mem64[stack + frame.pa0]
                a1 = mem64[stack + frame.ord]
                invoke pmm.pmm_free_order
                a0 = mem64[stack + frame.pa1]
                a1 = mem64[stack + frame.ord]
                invoke pmm.pmm_free_order
                t0 = err.ERR_QUOTA
                mem64[stack + frame.res] = t0
                goto .err_uncharge_keep

            .got_sp:
                a0 <<= 1
                mem64[stack + frame.e0] = a0
                a2 = mem64[stack + frame.jidx]
                a3 = 1
                mem32[t0 + ipc.StreamEndRec.owner_job_idx] = a2:32
                mem32[t0 + ipc.StreamEndRec.in_use] = a3:32
                mem32[t0 + ipc.StreamEndRec.ref_count] = a3:32
                mem32[t0 + ipc.StreamEndRec.cap_bytes] = cap:32
                a3 = 0
                mem32[t0 + ipc.StreamEndRec.head] = a3:32
                mem32[t0 + ipc.StreamEndRec.tail] = a3:32
                mem32[t0 + ipc.StreamEndRec.shut_flags] = a3:32
                mem32[t0 + ipc.StreamEndRec.peer_closed] = a3:32
                movi @a3, typ.GROUDON_HHDM_BASE
                a1 = mem64[stack + frame.pa0]
                a3 += a1
                mem64[t0 + ipc.StreamEndRec.ring_va] = a3
                a3 = mem64[stack + frame.ord]
                mem32[t0 + ipc.StreamEndRec.ring_order] = a3:32
                a3 = mem64[stack + frame.rmask]
                mem32[t0 + ipc.StreamEndRec.ring_mask] = a3:32

                t0 += ipc.StreamEndRec.SIZE
                a3 = 1
                mem32[t0 + ipc.StreamEndRec.owner_job_idx] = a2:32
                mem32[t0 + ipc.StreamEndRec.in_use] = a3:32
                mem32[t0 + ipc.StreamEndRec.ref_count] = a3:32
                mem32[t0 + ipc.StreamEndRec.cap_bytes] = cap:32
                a3 = 0
                mem32[t0 + ipc.StreamEndRec.head] = a3:32
                mem32[t0 + ipc.StreamEndRec.tail] = a3:32
                mem32[t0 + ipc.StreamEndRec.shut_flags] = a3:32
                mem32[t0 + ipc.StreamEndRec.peer_closed] = a3:32
                movi @a3, typ.GROUDON_HHDM_BASE
                a1 = mem64[stack + frame.pa1]
                a3 += a1
                mem64[t0 + ipc.StreamEndRec.ring_va] = a3
                a3 = mem64[stack + frame.ord]
                mem32[t0 + ipc.StreamEndRec.ring_order] = a3:32
                a3 = mem64[stack + frame.rmask]
                mem32[t0 + ipc.StreamEndRec.ring_mask] = a3:32

                addr @a0, ipc_lock
                a1 := t1
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                a0 := pidx
                a1 = typ.OBJ_BYTE_STREAM
                a2 = mem64[stack + frame.e0]
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                mem64[stack + frame.h0] = r0

                a0 := pidx
                a1 = typ.OBJ_BYTE_STREAM
                a2 = mem64[stack + frame.e0]
                a2 += 1
                movi @a3, typ.RIGHT_ALL
                invoke core_handle_alloc_locked
                if r1 ~= err.OK then
                    mem64[stack + frame.res] = r1
                    goto .rel_core
                end
                mem64[stack + frame.h1] = r0

                addr_stack @a1, frame.pair_h
                t0 = mem64[stack + frame.h0]
                mem64[a1 + 0] = t0
                t0 = mem64[stack + frame.h1]
                mem64[a1 + 8] = t0
                t0 = err.OK
                mem64[stack + frame.res] = t0
                goto .rel_core

            .err_uncharge:
                t0 = err.ERR_OOM
                mem64[stack + frame.res] = t0
            .err_uncharge_keep:
                a0 = mem64[stack + frame.jidx]
                a1 = mem64[stack + frame.rmask]
                a1 += 1
                a1 <<= 1
                invoke core_job_uncharge_locked

            .rel_core:
                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end
                a0 := out_va
                addr_stack @a1, frame.pair_h
                a2 = 16
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    r1 := r0
                    r0 = 0
                    goto .done
                end
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_sys_stream_write(arg0=stream_h, arg1=user_buf, arg2=len, cpu) -> (ret0=written, ret1=err)
    // Supports BOTH Early Console Stream (idx=1, per-call stack buffer!) AND bidirectional ByteStream pairs (idx>=2)!
    align 4
    contract core_sys_stream_write
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 576
        stack_net 0
    end
    core_sys_stream_write:
        do
            let in_sh @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2
            let ubuf @ abi.s0, ulen @ abi.s1, idx @ abi.s2, saved @ abi.s3, wr @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, res: u64, peer_p: u64, c1: u64, sbuf: u8[256]), align 16
                mem64[stack + frame.sh_s] = in_sh
                ubuf = in_buf
                ulen = in_len
                wr = 0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 = mem64[stack + frame.sh_s]
                a2 = typ.OBJ_BYTE_STREAM
                a3 = typ.RIGHT_WRITE
                invoke core_handle_resolve_locked
                idx := r0
                mem64[stack + frame.res] = r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end

                // Early Serial Console Stream (idx == 1)
                if idx == CONSOLE_STREAM_IDX then
                    if ulen == 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    if ulen >u 255 then
                        ulen = 255
                    end
                    addr_stack @a0, frame.sbuf
                    a1 := ubuf
                    a2 := ulen
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        r1 := r0
                        r0 = 0
                        goto .done
                    end
                    addr_stack @a0, frame.sbuf
                    t0 = 0
                    mem8[a0 + ulen] = t0
                    addr @a0, ipc_lock
                    a1 = lt.LOCK_RANK_PORT
                    invoke lck.lock_take
                    saved := r0
                    addr_stack @a0, frame.sbuf
                    invoke serial.write_cstr
                    addr @a0, ipc_lock
                    a1 := saved
                    a2 = lt.LOCK_RANK_PORT
                    invoke lck.lock_release
                    r0 := ulen
                    r1 = err.OK
                    goto .done
                end

                // Bidirectional ByteStream ring write into peer (idx ^ 1)
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                t0 = idx
                movi @t1, ipc.StreamEndRec.SIZE
                t0 *= t1
                addr @t1, streams_pool
                t0 += t1                                // self end

                a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                t1 = ipc.STREAM_SHUT_WR | ipc.STREAM_ABORT
                a0 &= t1
                if a0 ~= 0 then
                    t0 = err.ERR_PEER_CLOSED
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end
                a0:32 = mem32[t0 + ipc.StreamEndRec.peer_closed]
                if a0:32 ~= 0 then
                    t0 = err.ERR_PEER_CLOSED
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end

                a1 = idx
                if_arch x86
                    xor @a1, 1
                elseif_arch aarch64
                    eor @a1, @a1, 1
                end
                movi @t1, ipc.StreamEndRec.SIZE
                a1 *= t1
                addr @t1, streams_pool
                a1 += t1                                // peer end
                mem64[stack + frame.peer_p] = a1

                a0:32 = mem32[a1 + ipc.StreamEndRec.shut_flags]
                a0 &= ipc.STREAM_SHUT_RD | ipc.STREAM_ABORT
                if a0 ~= 0 then
                    t0 = err.ERR_PEER_CLOSED
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end
                if ulen == 0 then
                    t0 = err.OK
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end

                // Compute available space in peer's incoming ring
                a0:32 = mem32[a1 + ipc.StreamEndRec.head]
                a2:32 = mem32[a1 + ipc.StreamEndRec.tail]
                a0 -= a2                                // used
                a3:32 = mem32[a1 + ipc.StreamEndRec.cap_bytes]
                if a0 >=u a3 then
                    t0 = err.ERR_AGAIN
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end
                a3 -= a0                                // avail
                if ulen >u a3 then
                    ulen := a3
                end

                // Copy up to 2 contiguous chunks straight from user into peer.ring_va!
                a0:32 = mem32[a1 + ipc.StreamEndRec.head]
                t0:32 = mem32[a1 + ipc.StreamEndRec.ring_mask]
                a0 &= t0                                // start offset in ring
                t1 = t0
                t1 += 1                                 // phys_ring_size
                t1 -= a0                                // contig room until wrap
                if t1 >u ulen then
                    t1 := ulen
                end
                mem64[stack + frame.c1] = t1

                a2 := t1                                // len1
                a3 = mem64[a1 + ipc.StreamEndRec.ring_va]
                a0 += a3                                // dst1
                a1 := ubuf                              // src1
                invoke uacc.copy_from_user
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_ipc
                end

                a2 = ulen
                a3 = mem64[stack + frame.c1]
                a2 -= a3                                // len2
                if a2 ~= 0 then
                    a0 = mem64[stack + frame.peer_p]
                    a0 = mem64[a0 + ipc.StreamEndRec.ring_va] // dst2 = ring start
                    a1 = ubuf
                    a1 += a3                            // src2
                    invoke uacc.copy_from_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.res] = r0
                        goto .rel_ipc
                    end
                end

                // Commit peer.head += ulen & notify peer with SIG_READABLE!
                a1 = mem64[stack + frame.peer_p]
                a0:32 = mem32[a1 + ipc.StreamEndRec.head]
                a0:32 += ulen:32
                mem32[a1 + ipc.StreamEndRec.head] = a0:32
                wr := ulen

                a0 = typ.OBJ_BYTE_STREAM
                a1 = idx
                if_arch x86
                    xor @a1, 1
                elseif_arch aarch64
                    eor @a1, @a1, 1
                end
                a2 = ipc.SIG_READABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                if wr ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := wr
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_stream_read(arg0=stream_h, arg1=user_buf, arg2=len, cpu) -> (ret0=read_bytes, ret1=err)
    // Returns (0, OK) on clean EOF after draining, ERR_AGAIN if empty & open, ERR_PEER_CLOSED on STREAM_ABORT!
    align 4
    contract core_sys_stream_read
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 448
        stack_net 0
    end
    core_sys_stream_read:
        do
            let in_sh @ abi.arg0, in_buf @ abi.arg1, in_len @ abi.arg2
            let ubuf @ abi.s0, ulen @ abi.s1, idx @ abi.s2, saved @ abi.s3, rd @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(sh_s: u64, res: u64, self_p: u64, c1: u64), align 16
                mem64[stack + frame.sh_s] = in_sh
                ubuf = in_buf
                ulen = in_len
                rd = 0

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 = mem64[stack + frame.sh_s]
                a2 = typ.OBJ_BYTE_STREAM
                a3 = typ.RIGHT_READ
                invoke core_handle_resolve_locked
                idx := r0
                mem64[stack + frame.res] = r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                t0 = mem64[stack + frame.res]
                if t0 ~= err.OK then
                    r0 = 0
                    r1 := t0
                    goto .done
                end
                if idx == CONSOLE_STREAM_IDX then
                    if ulen == 0 then
                        r0 = 0
                        r1 = err.OK
                        goto .done
                    end
                    if ulen >u 256 then
                        ulen = 256
                    end
                    addr @a0, ipc_lock
                    a1 = lt.LOCK_RANK_PORT
                    invoke lck.lock_take
                    saved := r0
                    invoke core_console_poll_rx_ipc_locked
                    addr @t0, console_rx_head
                    a0:32 = mem32[t0]
                    addr @t0, console_rx_tail
                    a1:32 = mem32[t0]
                    rd = 0
                    while a1:32 ~= a0:32 do
                        if rd >=u ulen then
                            break
                        end
                        a2 = a1
                        a2 &= 255
                        addr @t1, console_rx_buf
                        t1 = mem8[t1 + a2]
                        addr @a3, stream_tmp_buf
                        mem8[a3 + rd] = t1
                        a1:32 += 1
                        rd += 1
                    end
                    mem32[t0] = a1:32
                    addr @a0, ipc_lock
                    a1 := saved
                    a2 = lt.LOCK_RANK_PORT
                    invoke lck.lock_release
                    if rd == 0 then
                        r0 = 0
                        r1 = err.ERR_AGAIN
                        goto .done
                    end
                    a0 := ubuf
                    addr @a1, stream_tmp_buf
                    a2 := rd
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        r0 = 0
                        r1 = err.ERR_FAULT
                    else
                        r0 := rd
                        r1 = err.OK
                    end
                    goto .done
                end
                if idx <u 2 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                t0 = idx
                movi @t1, ipc.StreamEndRec.SIZE
                t0 *= t1
                addr @t1, streams_pool
                t0 += t1
                mem64[stack + frame.self_p] = t0

                a1 = idx
                if_arch x86
                    xor @a1, 1
                elseif_arch aarch64
                    eor @a1, @a1, 1
                end
                movi @t1, ipc.StreamEndRec.SIZE
                a1 *= t1
                addr @t1, streams_pool
                a1 += t1                                // peer end

                // STREAM_ABORT takes precedence over unread bytes & clean EOF!
                a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                a2:32 = mem32[a1 + ipc.StreamEndRec.shut_flags]
                a0 |= a2
                a0 &= ipc.STREAM_ABORT
                if a0 ~= 0 then
                    t0 = err.ERR_PEER_CLOSED
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end
                a0:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                a0 &= ipc.STREAM_SHUT_RD
                if a0 ~= 0 then
                    t0 = err.OK
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end

                // Check buffered bytes in self incoming ring
                a0:32 = mem32[t0 + ipc.StreamEndRec.head]
                a2:32 = mem32[t0 + ipc.StreamEndRec.tail]
                a0 -= a2                                // avail
                if a0 == 0 then
                    a2:32 = mem32[t0 + ipc.StreamEndRec.peer_closed]
                    if a2:32 ~= 0 then
                        t0 = err.OK                     // clean EOF!
                    else
                        a2:32 = mem32[a1 + ipc.StreamEndRec.shut_flags]
                        a2 &= ipc.STREAM_SHUT_WR
                        if a2 ~= 0 then
                            t0 = err.OK                 // peer half-closed WR -> clean EOF!
                        else
                            t0 = err.ERR_AGAIN
                        end
                    end
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end
                if ulen == 0 then
                    t0 = err.OK
                    mem64[stack + frame.res] = t0
                    goto .rel_ipc
                end
                if ulen >u a0 then
                    ulen := a0
                end

                // Copy up to 2 contiguous chunks straight to user!
                a1:32 = mem32[t0 + ipc.StreamEndRec.tail]
                a2:32 = mem32[t0 + ipc.StreamEndRec.ring_mask]
                a1 &= a2
                t1 = a2
                t1 += 1
                t1 -= a1                                // contig bytes until wrap
                if t1 >u ulen then
                    t1 := ulen
                end
                mem64[stack + frame.c1] = t1

                a2 := t1                                // len1
                a3 = mem64[t0 + ipc.StreamEndRec.ring_va]
                a1 += a3                                // src1
                a0 := ubuf                              // dst1
                invoke uacc.copy_to_user
                if r0 ~= err.OK then
                    mem64[stack + frame.res] = r0
                    goto .rel_ipc
                end

                a2 = ulen
                a3 = mem64[stack + frame.c1]
                a2 -= a3                                // len2
                if a2 ~= 0 then
                    a1 = mem64[stack + frame.self_p]
                    a1 = mem64[a1 + ipc.StreamEndRec.ring_va]
                    a0 = ubuf
                    a0 += a3
                    invoke uacc.copy_to_user
                    if r0 ~= err.OK then
                        mem64[stack + frame.res] = r0
                        goto .rel_ipc
                    end
                end

                // Commit self.tail += ulen & notify peer with SIG_WRITABLE!
                t0 = mem64[stack + frame.self_p]
                a0:32 = mem32[t0 + ipc.StreamEndRec.tail]
                a0:32 += ulen:32
                mem32[t0 + ipc.StreamEndRec.tail] = a0:32
                rd := ulen

                a0 = typ.OBJ_BYTE_STREAM
                a1 = idx
                if_arch x86
                    xor @a1, 1
                elseif_arch aarch64
                    eor @a1, @a1, 1
                end
                a2 = ipc.SIG_WRITABLE
                invoke core_port_notify_ipc_locked
                t0 = err.OK
                mem64[stack + frame.res] = t0

            .rel_ipc:
                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                if rd ~= 0 then
                    a0 = CORE_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                end
                r0 := rd
                r1 = mem64[stack + frame.res]
            .done:
            end
            ret
        end

    // core_sys_stream_half_close(arg0=stream_h, arg1=flags, cpu) -> (ret0=0, ret1=err)
    align 4
    contract core_sys_stream_half_close
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_sys_stream_half_close:
        do
            let in_sh @ abi.arg0, in_flg @ abi.arg1
            let sh @ abi.s0, flg @ abi.s1, idx @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if in_flg == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = in_flg
            t0 &= ~(ipc.STREAM_SHUT_WR | ipc.STREAM_SHUT_RD | ipc.STREAM_ABORT)
            if t0 ~= 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sh = in_sh
                flg = in_flg

                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := sh
                a2 = typ.OBJ_BYTE_STREAM
                a3 = 0
                invoke core_handle_resolve_locked
                idx := r0
                res := r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                if res ~= err.OK then
                    r0 = 0
                    r1 := res
                    goto .done
                end
                if idx <u 2 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                t0 = idx
                movi @t1, ipc.StreamEndRec.SIZE
                t0 *= t1
                addr @t1, streams_pool
                t0 += t1
                t1:32 = mem32[t0 + ipc.StreamEndRec.shut_flags]
                t1 |= flg
                mem32[t0 + ipc.StreamEndRec.shut_flags] = t1:32

                // Notify peer Port bindings!
                a0 = typ.OBJ_BYTE_STREAM
                a1 = idx
                if_arch x86
                    xor @a1, 1
                elseif_arch aarch64
                    eor @a1, @a1, 1
                end
                a2 = ipc.SIG_PEER_CLOSED | ipc.SIG_READABLE | ipc.SIG_WRITABLE
                invoke core_port_notify_ipc_locked

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release

                a0 = CORE_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others
                r0 = 0
                r1 = err.OK
            .done:
            end
            ret
        end

    // core_get_job_cpu_ns(arg0=job_idx) -> ret0=cpu_ns_total (diagnostic helper for M4 Job-fair verification)
    align 4
    contract core_get_job_cpu_ns
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    core_get_job_cpu_ns:
        do
            let jidx @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            r0 := jidx
            movi @t0, st.JobObj.SIZE
            r0 *= t0
            addr @t0, jobs_pool
            r0 += t0
            r0 = mem64[r0 + st.JobObj.cpu_ns_total]
            ret
        end

    // ---- L3 -> L4 Thin Bridge Primitives & Verified Device Callback Dispatch ----

    // core_set_dev_callbacks(arg0=tbl_ptr) — L5 registers [teardown_fn, poll_fn] table at boot
    align 4
    contract core_set_dev_callbacks
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0
        stack_max 0
        stack_net 0
    end
    core_set_dev_callbacks:
        do
            let ptr @ abi.arg0, t0 @ abi.t0
            addr @t0, dev_cb_ptr
            mem64[t0] = ptr
            ret
        end

    // core_call_dev_teardown(arg0=proc_idx, cpu) — invoke registered L4 teardown callback (outside core_lock!)
    align 4
    contract core_call_dev_teardown
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 416
        stack_net 0
    end
    core_call_dev_teardown:
        do
            let pidx @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, dev_cb_ptr
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t0 = mem64[t1 + 0]
                    if t0 ~= 0 then
                        if_arch x86
                            call @t0            // advise:contract lt.cb_dev_teardown_fn
                        elseif_arch aarch64
                            blr @t0             // advise:contract lt.cb_dev_teardown_fn
                        end
                    end
                end
            end
            ret
        end

    // core_destroy_user_root(arg0=root_pa, cpu) — Frees all private user PT pages bottom-up (NEVER touches kernel upper half!)
    align 4
    contract core_destroy_user_root
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_destroy_user_root:
        do
            let in_root @ abi.arg0
            let rpa @ abi.s0, i4 @ abi.s1, l3 @ abi.s2, i3 @ abi.s3, l2 @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1

            if in_root == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(i2: u64), align 16
                rpa = in_root
                i4 = 0
                while i4 <u CORE_USER_L4_END do
                    movi @t0, typ.GROUDON_HHDM_BASE
                    t0 += rpa
                    t1 = mem64[t0 + i4 * 8]
                    t0 = t1
                    t0 &= 1
                    if t0 ~= 0 then
                        movi @t0, CORE_PT_ADDR_MASK
                        l3 = t1
                        l3 &= t0
                        i3 = 0
                        while i3 <u 512 do
                            movi @t0, typ.GROUDON_HHDM_BASE
                            t0 += l3
                            t1 = mem64[t0 + i3 * 8]
                            t0 = t1
                            t0 &= 1
                            if t0 ~= 0 then
                                movi @t0, CORE_PT_ADDR_MASK
                                l2 = t1
                                l2 &= t0
                                t0 = 0
                                mem64[stack + frame.i2] = t0
                                while t0 <u 512 do
                                    movi @a0, typ.GROUDON_HHDM_BASE
                                    a0 += l2
                                    t1 = mem64[a0 + t0 * 8]
                                    a0 = t1
                                    a0 &= 1
                                    if a0 ~= 0 then
                                        a0 = t1
                                        a0 &= CORE_HUGE_MASK
                                        if a0 ~= CORE_HUGE_VAL then
                                            movi @a0, CORE_PT_ADDR_MASK
                                            a0 &= t1
                                            a1 = 0
                                            invoke pmm.pmm_free_order
                                        end
                                    end
                                    t0 = mem64[stack + frame.i2]
                                    t0 += 1
                                    mem64[stack + frame.i2] = t0
                                end
                                a0 := l2
                                a1 = 0
                                invoke pmm.pmm_free_order
                            end
                            i3 += 1
                        end
                        a0 := l3
                        a1 = 0
                        invoke pmm.pmm_free_order
                    end
                    i4 += 1
                end
                a0 := rpa
                a1 = 0
                invoke pmm.pmm_free_order
            end
            ret
        end

    // core_reap_step(cpu) — Single-instance two-phase SMP deferred reaper (NO spinlocks held by caller!)
    // Safely recycles ThreadObj (keeping bound kstacks), ProcObj (preserving FaultRecord while ref_count>0),
    // VmSpace (after idle root detach & ASID flush), VmObj (HHDM unseal + batched global TLB shootdown + PMM free),
    // and JobObj (iterative parent cascade once ref_count==0 && mem_committed==0 && runnable_cnt==0).
    align 4
    contract core_reap_step
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_reap_step:
        do
            let i @ abi.s0, j @ abi.s1, saved @ abi.s2, sp_n @ abi.s3, vm_n @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(need_sd: u64, sub_sv: u64, p_ptr: u64), align 16
                // Non-blocking single-instance gate (guards BSS batch arrays & prevents redundant SMP work)
                addr @a0, core_reap_busy
                a1 = 1
                invoke atom.atomic_xchg_u64
                if r0 ~= 0 then
                    goto .busy_ret
                end
                sp_n = 0
                vm_n = 0
                t0 = 0
                mem64[stack + frame.need_sd] = t0

                // ==== PHASE 1: Scan & detach under core_lock(1) ====
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                // 1A. Reap THREAD_DEAD threads under sched_lock (proves core_sched_finish_switch completed!)
                addr @a0, sched_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                mem64[stack + frame.sub_sv] = r0

                addr @t0, core_online_cpus
                i = mem64[t0]                           // skip idle slots 0..online_cpus-1
                while i <u st.MAX_THREADS do
                    t0 = i
                    movi @t1, st.ThreadObj.SIZE
                    t0 *= t1
                    addr @t1, threads_pool
                    t0 += t1
                    a0:32 = mem32[t0 + st.ThreadObj.in_use]
                    if a0:32 ~= 0 then
                        a0:32 = mem32[t0 + st.ThreadObj.state]
                        if a0:32 == st.THREAD_DEAD then
                            a0:32 = mem32[t0 + st.ThreadObj.on_cpu]
                            if a0:32 == 0 then
                                // Verify no CPU still lists tid as cpu_cur_tid[*]
                                a1 = 0
                                a2 = 0
                                addr @t1, core_online_cpus
                                a3 = mem64[t1]
                                while a1 <u a3 do
                                    addr @t1, cpu_cur_tid
                                    t1:32 = mem32[t1 + a1 * 4]
                                    if t1:32 == i:32 then
                                        a2 = 1
                                        break
                                    end
                                    a1 += 1
                                end
                                if a2 == 0 then
                                    a1:32 = mem32[t0 + st.ThreadObj.proc_idx]
                                    j = a1
                                    movi @t1, st.ProcObj.SIZE
                                    j *= t1
                                    addr @t1, procs_pool
                                    j += t1
                                    a2:32 = mem32[j + st.ProcObj.state]
                                    if a2:32 ~= st.PROC_SUSPENDED then
                                        a2:32 = mem32[j + st.ProcObj.live_threads]
                                        if a2:32 ~= 0 then
                                            a2:32 -= 1
                                            mem32[j + st.ProcObj.live_threads] = a2:32
                                        end
                                        // Recycle ThreadObj slot while preserving permanently bound kstack_top & kstack_slot!
                                        t1 = 0
                                        mem32[t0 + st.ThreadObj.in_use] = t1:32
                                        mem32[t0 + st.ThreadObj.state] = t1:32
                                        mem32[t0 + st.ThreadObj.proc_idx] = t1:32
                                        mem32[t0 + st.ThreadObj.job_idx] = t1:32
                                        mem64[t0 + st.ThreadObj.wake_deadline] = t1
                                        mem64[t0 + st.ThreadObj.futex_vmo_id] = t1
                                        mem64[t0 + st.ThreadObj.futex_space_id] = t1
                                        mem32[t0 + st.ThreadObj.port_wait_idx] = t1:32
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end

                addr @a0, sched_lock
                a1 = mem64[stack + frame.sub_sv]
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release

                // 1B & 1C. Detach execution resources & reclaim terminal ProcObjs (NEVER PID 1!)
                i = 2
                while i <u st.MAX_PROCS do
                    t0 = i
                    movi @t1, st.ProcObj.SIZE
                    t0 *= t1
                    addr @t1, procs_pool
                    t0 += t1
                    mem64[stack + frame.p_ptr] = t0
                    a0:32 = mem32[t0 + st.ProcObj.state]
                    if a0:32 == st.PROC_EXITED then
                        goto .chk_proc
                    elseif a0:32 == st.PROC_FAULTED then
                        goto .chk_proc
                    end
                    goto .next_proc

                .chk_proc:
                    // Ensure no pending or in-progress L4 device teardown for pidx `i`!
                    a1 = 1
                    if_arch x86
                        mov ecx, @i:32
                        shl @a1, cl
                    elseif_arch aarch64
                        lsl @a1, @a1, @i
                    end
                    addr @t1, dev_teardown_mask
                    a0 = mem64[t1]
                    addr @t1, dev_teardown_inprog
                    t1 = mem64[t1]
                    a0 |= t1
                    a0 &= a1
                    if a0 ~= 0 then
                        goto .next_proc
                    end

                    // 1B: Detach VmSpace & drop alive ref once ZERO threads remain for pidx `i`
                    a0:32 = mem32[t0 + st.ProcObj.pad0]
                    if a0:32 == 0 then
                        j = 0
                        a2 = 0
                        while j <u st.MAX_THREADS do
                            t1 = j
                            movi @a3, st.ThreadObj.SIZE
                            t1 *= a3
                            addr @a3, threads_pool
                            t1 += a3
                            a3:32 = mem32[t1 + st.ThreadObj.in_use]
                            if a3:32 ~= 0 then
                                a3:32 = mem32[t1 + st.ThreadObj.proc_idx]
                                if a3:32 == i:32 then
                                    a2 = 1
                                    break
                                end
                            end
                            j += 1
                        end
                        if a2 ~= 0 then
                            goto .next_proc
                        end
                        // All threads of pidx `i` are completely reaped & off-CPU!
                        t0 = mem64[stack + frame.p_ptr]
                        a0 = 1
                        mem32[t0 + st.ProcObj.pad0] = a0:32
                        a1:32 = mem32[t0 + st.ProcObj.vmspace_idx]
                        a0 = 0
                        mem32[t0 + st.ProcObj.vmspace_idx] = a0:32
                        if a1:32 <u st.MAX_VMSPACES then
                            t1 = a1
                            t1 <<= 6
                            addr @a2, vmspaces_pool
                            t1 += a2
                            a2:32 = mem32[t1 + st.VmSpaceRec.ref_count]
                            if a2:32 ~= 0 then
                                a2:32 -= 1
                                mem32[t1 + st.VmSpaceRec.ref_count] = a2:32
                            end
                        end
                        // Drop ProcObj's alive execution ref (if overseer holds k_proc_h, FaultRecord stays readable!)
                        a2:32 = mem32[t0 + st.ProcObj.ref_count]
                        if a2:32 ~= 0 then
                            a2:32 -= 1
                            mem32[t0 + st.ProcObj.ref_count] = a2:32
                        end
                    end

                    // 1C: Reclaim ProcObj slot ONLY once exec detached (pad0==1) AND ref_count == 0!
                    t0 = mem64[stack + frame.p_ptr]
                    a0:32 = mem32[t0 + st.ProcObj.ref_count]
                    if a0:32 == 0 then
                        // Clear any PortBindRec targeting (OBJ_PROC, i) under ipc_lock(5)!
                        addr @a0, ipc_lock
                        a1 = lt.LOCK_RANK_PORT
                        invoke lck.lock_take
                        mem64[stack + frame.sub_sv] = r0
                        j = 0
                        while j <u ipc.MAX_PORT_BINDS do
                            t1 = j
                            movi @a2, ipc.PortBindRec.SIZE
                            t1 *= a2
                            addr @a2, binds_pool
                            t1 += a2
                            a2:32 = mem32[t1 + ipc.PortBindRec.in_use]
                            if a2:32 ~= 0 then
                                a2 = mem16[t1 + ipc.PortBindRec.target_kind]
                                if a2 == typ.OBJ_PROC then
                                    a2 = mem16[t1 + ipc.PortBindRec.target_idx]
                                    if a2 == i then
                                        a3:32 = mem32[t1 + ipc.PortBindRec.enqueued]
                                        if a3:32 == 0 then
                                            // Refund idle bind's reserved CQ credit!
                                            a2:32 = mem32[t1 + ipc.PortBindRec.port_idx]
                                            a2 <<= 6
                                            addr @a3, ports_pool
                                            a2 += a3
                                            a3:32 = mem32[a2 + ipc.PortObj.cq_reserved]
                                            if a3:32 ~= 0 then
                                                a3:32 -= 1
                                                mem32[a2 + ipc.PortObj.cq_reserved] = a3:32
                                            end
                                        end
                                        a2 = 0
                                        mem32[t1 + ipc.PortBindRec.in_use] = a2:32
                                    end
                                end
                            end
                            j += 1
                        end
                        addr @a0, ipc_lock
                        a1 = mem64[stack + frame.sub_sv]
                        a2 = lt.LOCK_RANK_PORT
                        invoke lck.lock_release

                        // Drop ProcObj's Job ref and mark ProcObj slot PROC_UNUSED!
                        t0 = mem64[stack + frame.p_ptr]
                        a1:32 = mem32[t0 + st.ProcObj.job_idx]
                        if a1:32 <u st.MAX_JOBS then
                            t1 = a1
                            movi @a2, st.JobObj.SIZE
                            t1 *= a2
                            addr @a2, jobs_pool
                            t1 += a2
                            a2:32 = mem32[t1 + st.JobObj.ref_count]
                            if a2:32 ~= 0 then
                                a2:32 -= 1
                                mem32[t1 + st.JobObj.ref_count] = a2:32
                            end
                        end
                        a0 = 0
                        mem32[t0 + st.ProcObj.state] = a0:32
                        mem64[t0 + st.ProcObj.id] = a0
                        mem32[t0 + st.ProcObj.pad0] = a0:32
                        mem32[t0 + st.ProcObj.fault_latched] = a0:32
                        mem32[t0 + st.ProcObj.job_idx] = a0:32
                    end

                .next_proc:
                    i += 1
                end

                // 1D. Collect dead VmSpaces (in_use==1 && ref_count==0), detaching VMAs & dropping VmObj refs!
                i = 0
                while i <u st.MAX_VMSPACES do
                    if sp_n >=u REAP_MAX_SPACES then
                        break
                    end
                    t0 = i
                    t0 <<= 6
                    addr @t1, vmspaces_pool
                    t0 += t1
                    a0:32 = mem32[t0 + st.VmSpaceRec.in_use]
                    if a0:32 == 1 then
                        a0:32 = mem32[t0 + st.VmSpaceRec.ref_count]
                        if a0:32 == 0 then
                            a0 = 2                      // reaping
                            mem32[t0 + st.VmSpaceRec.in_use] = a0:32
                            a1:32 = mem32[t0 + st.VmSpaceRec.vma_count]
                            a0 = 0
                            mem32[t0 + st.VmSpaceRec.vma_count] = a0:32
                            mem64[stack + frame.p_ptr] = t0

                            // Drop every VMA's VmObj map_count, write_maps & ref_count!
                            j = 0
                            while j <u a1 do
                                t0 = i
                                movi @t1, st.MAX_VMAS_PER_SPACE * st.VmaNode.SIZE
                                t0 *= t1
                                addr @t1, vmas_pool
                                t0 += t1
                                a2 = j
                                movi @t1, st.VmaNode.SIZE
                                a2 *= t1
                                t0 += a2
                                a2:32 = mem32[t0 + st.VmaNode.vmo_idx]
                                movi @t1, 0xffffffff
                                if a2:32 ~= t1:32 then
                                    if a2:32 <u st.MAX_VMOBJS then
                                        t1 = a2
                                        t1 <<= 6
                                        addr @a3, vmobjs_pool
                                        t1 += a3
                                        a3:32 = mem32[t1 + st.VmObjRec.map_count]
                                        if a3:32 ~= 0 then
                                            a3:32 -= 1
                                            mem32[t1 + st.VmObjRec.map_count] = a3:32
                                        end
                                        a3:32 = mem32[t0 + st.VmaNode.prot]
                                        a3 &= mm.VM_PROT_WRITE
                                        if a3 ~= 0 then
                                            a3:32 = mem32[t1 + st.VmObjRec.write_maps]
                                            if a3:32 ~= 0 then
                                                a3:32 -= 1
                                                mem32[t1 + st.VmObjRec.write_maps] = a3:32
                                            end
                                        end
                                        a3:32 = mem32[t1 + st.VmObjRec.ref_count]
                                        if a3:32 ~= 0 then
                                            a3:32 -= 1
                                            mem32[t1 + st.VmObjRec.ref_count] = a3:32
                                        end
                                    end
                                end
                                j += 1
                            end

                            // Stash for Phase 2 off-lock ASID flush + PT reclamation
                            t0 = mem64[stack + frame.p_ptr]
                            addr @t1, reap_sp_idx
                            mem32[t1 + sp_n * 4] = i:32
                            a0:32 = mem32[t0 + st.VmSpaceRec.asid]
                            addr @t1, reap_sp_asid
                            mem32[t1 + sp_n * 4] = a0:32
                            a0 = mem64[t0 + st.VmSpaceRec.root_pa]
                            addr @t1, reap_sp_root
                            mem64[t1 + sp_n * 8] = a0
                            sp_n += 1
                        end
                    end
                    i += 1
                end

                // 1E. Collect dead VmObjs (in_use==1 && ref_count==0 && map_count==0 && !RING_PINNED)!
                i = 0
                while i <u st.MAX_VMOBJS do
                    if vm_n >=u REAP_MAX_VMOS then
                        break
                    end
                    t0 = i
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    a0:32 = mem32[t0 + st.VmObjRec.in_use]
                    if a0:32 == 1 then
                        a0:32 = mem32[t0 + st.VmObjRec.ref_count]
                        if a0:32 == 0 then
                            a0:32 = mem32[t0 + st.VmObjRec.map_count]
                            if a0:32 == 0 then
                                a0 = mem16[t0 + st.VmObjRec.flags]
                                a1 = a0
                                a1 &= mm.VMO_F_RING_PINNED
                                if a1 == 0 then
                                    a1 = 2              // reaping
                                    mem32[t0 + st.VmObjRec.in_use] = a1:32
                                    mem64[stack + frame.p_ptr] = t0
                                    // If VMO_F_SEALED_EXEC: restore HHDM RW+NX BEFORE global shootdown + PMM free!
                                    a1 = a0
                                    a1 &= mm.VMO_F_SEALED_EXEC
                                    if a1 ~= 0 then
                                        j = 0
                                        a2 = mem64[t0 + st.VmObjRec.page_count]
                                        while j <u a2 do
                                            t0 = mem64[stack + frame.p_ptr]
                                            t1 = mem64[t0 + st.VmObjRec.pages_pa_va]
                                            a0 = mem64[t1 + j * 8]
                                            a1 = 0      // restore RW+NX!
                                            invoke vmm.vmm_hhdm_set_ro
                                            t0 = mem64[stack + frame.p_ptr]
                                            a2 = mem64[t0 + st.VmObjRec.page_count]
                                            j += 1
                                        end
                                        t1 = 1
                                        mem64[stack + frame.need_sd] = t1
                                    end
                                    addr @t1, reap_vm_idx
                                    mem32[t1 + vm_n * 4] = i:32
                                    vm_n += 1
                                end
                            end
                        end
                    end
                    i += 1
                end

                // 1F. Reap dead JobObjs (leaf-first iterative cascade, never Root Job 0!)
                j = 0
                while j <u 4 do
                    i = 1
                    while i <u st.MAX_JOBS do
                        t0 = i
                        movi @t1, st.JobObj.SIZE
                        t0 *= t1
                        addr @t1, jobs_pool
                        t0 += t1
                        a0:32 = mem32[t0 + st.JobObj.in_use]
                        if a0:32 ~= 0 then
                            a0:32 = mem32[t0 + st.JobObj.ref_count]
                            if a0:32 == 0 then
                                a0 = mem64[t0 + st.JobObj.mem_committed]
                                if a0 == 0 then
                                    a0:32 = mem32[t0 + st.JobObj.runnable_cnt]
                                    if a0:32 == 0 then
                                        a1:32 = mem32[t0 + st.JobObj.parent_idx]
                                        if a1:32 <u st.MAX_JOBS then
                                            t1 = a1
                                            movi @a2, st.JobObj.SIZE
                                            t1 *= a2
                                            addr @a2, jobs_pool
                                            t1 += a2
                                            a2:32 = mem32[t1 + st.JobObj.ref_count]
                                            if a2:32 ~= 0 then
                                                a2:32 -= 1
                                                mem32[t1 + st.JobObj.ref_count] = a2:32
                                            end
                                        end
                                        a0 = 0
                                        mem32[t0 + st.JobObj.in_use] = a0:32
                                        mem64[t0 + st.JobObj.id] = a0
                                        mem32[t0 + st.JobObj.parent_idx] = a0:32
                                    end
                                end
                            end
                        end
                        i += 1
                    end
                    j += 1
                end

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release

                // ==== PHASE 2: Off-lock batched TLB shootdown + PT & PMM page freeing ====
                t0 = mem64[stack + frame.need_sd]
                if t0 ~= 0 then
                    invoke core_tlb_shootdown_all
                end

                i = 0
                while i <u sp_n do
                    addr @t0, reap_sp_asid
                    a0:32 = mem32[t0 + i * 4]
                    invoke tlb.tlb_flush_user_asid
                    addr @t0, reap_sp_root
                    a0 = mem64[t0 + i * 8]
                    invoke core_destroy_user_root
                    i += 1
                end

                i = 0
                while i <u vm_n do
                    addr @t0, reap_vm_idx
                    t0:32 = mem32[t0 + i * 4]
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    mem64[stack + frame.p_ptr] = t0
                    a2 = mem64[t0 + st.VmObjRec.page_count]
                    j = 0
                    while j <u a2 do
                        t0 = mem64[stack + frame.p_ptr]
                        t1 = mem64[t0 + st.VmObjRec.pages_pa_va]
                        a0 = mem64[t1 + j * 8]
                        a1 = 0
                        invoke pmm.pmm_free_order       // safely skips pinned/quarantined frames!
                        t0 = mem64[stack + frame.p_ptr]
                        a2 = mem64[t0 + st.VmObjRec.page_count]
                        j += 1
                    end
                    t0 = mem64[stack + frame.p_ptr]
                    a0 = mem64[t0 + st.VmObjRec.page_count]
                    invoke core_vmo_pa_order
                    a1 := r0
                    t0 = mem64[stack + frame.p_ptr]
                    a0 = mem64[t0 + st.VmObjRec.pages_pa_va]
                    movi @t1, typ.GROUDON_HHDM_BASE
                    a0 -= t1
                    invoke pmm.pmm_free_order
                    i += 1
                end

                // ==== PHASE 3: Finalize slots, uncharge Jobs & run final Job cascade ====
                t0 = sp_n
                t0 |= vm_n
                if t0 ~= 0 then
                    addr @a0, core_lock
                    a1 = lt.LOCK_RANK_JOB
                    invoke lck.lock_take
                    saved := r0

                    i = 0
                    while i <u sp_n do
                        addr @t0, reap_sp_idx
                        t0:32 = mem32[t0 + i * 4]
                        t0 <<= 6
                        addr @t1, vmspaces_pool
                        t0 += t1
                        a1:32 = mem32[t0 + st.VmSpaceRec.owner_job_idx]
                        if a1:32 <u st.MAX_JOBS then
                            t1 = a1
                            movi @a2, st.JobObj.SIZE
                            t1 *= a2
                            addr @a2, jobs_pool
                            t1 += a2
                            a2:32 = mem32[t1 + st.JobObj.ref_count]
                            if a2:32 ~= 0 then
                                a2:32 -= 1
                                mem32[t1 + st.JobObj.ref_count] = a2:32
                            end
                        end
                        a0 = 0
                        mem32[t0 + st.VmSpaceRec.in_use] = a0:32
                        mem64[t0 + st.VmSpaceRec.root_pa] = a0
                        mem64[t0 + st.VmSpaceRec.id] = a0
                        i += 1
                    end

                    i = 0
                    while i <u vm_n do
                        addr @t0, reap_vm_idx
                        t0:32 = mem32[t0 + i * 4]
                        t0 <<= 6
                        addr @t1, vmobjs_pool
                        t0 += t1
                        mem64[stack + frame.p_ptr] = t0
                        a0:32 = mem32[t0 + st.VmObjRec.owner_job_idx]
                        a1 = mem64[t0 + st.VmObjRec.size_bytes]
                        invoke core_job_uncharge_locked
                        t0 = mem64[stack + frame.p_ptr]
                        a1:32 = mem32[t0 + st.VmObjRec.owner_job_idx]
                        if a1:32 <u st.MAX_JOBS then
                            t1 = a1
                            movi @a2, st.JobObj.SIZE
                            t1 *= a2
                            addr @a2, jobs_pool
                            t1 += a2
                            a2:32 = mem32[t1 + st.JobObj.ref_count]
                            if a2:32 ~= 0 then
                                a2:32 -= 1
                                mem32[t1 + st.JobObj.ref_count] = a2:32
                            end
                        end
                        a0 = 0
                        mem32[t0 + st.VmObjRec.in_use] = a0:32
                        mem64[t0 + st.VmObjRec.id] = a0
                        mem64[t0 + st.VmObjRec.pages_pa_va] = a0
                        mem16[t0 + st.VmObjRec.flags] = a0
                        i += 1
                    end

                    // Final Job cascade now that VmSpaces/VmObjs have uncharged & dropped Job refs!
                    j = 0
                    while j <u 4 do
                        i = 1
                        while i <u st.MAX_JOBS do
                            t0 = i
                            movi @t1, st.JobObj.SIZE
                            t0 *= t1
                            addr @t1, jobs_pool
                            t0 += t1
                            a0:32 = mem32[t0 + st.JobObj.in_use]
                            if a0:32 ~= 0 then
                                a0:32 = mem32[t0 + st.JobObj.ref_count]
                                if a0:32 == 0 then
                                    a0 = mem64[t0 + st.JobObj.mem_committed]
                                    if a0 == 0 then
                                        a0:32 = mem32[t0 + st.JobObj.runnable_cnt]
                                        if a0:32 == 0 then
                                            a1:32 = mem32[t0 + st.JobObj.parent_idx]
                                            if a1:32 <u st.MAX_JOBS then
                                                t1 = a1
                                                movi @a2, st.JobObj.SIZE
                                                t1 *= a2
                                                addr @a2, jobs_pool
                                                t1 += a2
                                                a2:32 = mem32[t1 + st.JobObj.ref_count]
                                                if a2:32 ~= 0 then
                                                    a2:32 -= 1
                                                    mem32[t1 + st.JobObj.ref_count] = a2:32
                                                end
                                            end
                                            a0 = 0
                                            mem32[t0 + st.JobObj.in_use] = a0:32
                                            mem64[t0 + st.JobObj.id] = a0
                                            mem32[t0 + st.JobObj.parent_idx] = a0:32
                                        end
                                    end
                                end
                            end
                            i += 1
                        end
                        j += 1
                    end

                    addr @a0, core_lock
                    a1 := saved
                    a2 = lt.LOCK_RANK_JOB
                    invoke lck.lock_release
                end

                addr @a0, core_reap_busy
                a1 = 0
                invoke atom.atomic_store_rel_u64
            .busy_ret:
            end
            ret
        end

    // core_drain_dev_teardowns(cpu) — atomically claim dev_teardown_mask, invoke L4 teardown, then run deferred reaper!
    align 4
    contract core_drain_dev_teardowns
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 464
        stack_net 0
    end
    core_drain_dev_teardowns:
        do
            let mask @ abi.s0, i @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @a0, dev_teardown_mask
                a1 = 0
                invoke atom.atomic_xchg_u64
                mask := r0
                if mask ~= 0 then
                    addr @a0, dev_teardown_inprog
                    a1 := mask
                    invoke atom.atomic_store_rel_u64
                    i = 0
                    while i <u st.MAX_PROCS do
                        t0 = mask
                        t0 &= 1
                        if t0 ~= 0 then
                            a0 := i
                            invoke core_call_dev_teardown
                        end
                        mask >>= 1
                        i += 1
                    end
                    addr @a0, dev_teardown_inprog
                    a1 = 0
                    invoke atom.atomic_store_rel_u64
                end
                invoke core_reap_step
            end
            ret
        end

    // core_call_dev_poll(cpu) — drain pending teardowns + invoke registered L4 device poll callback
    align 4
    contract core_call_dev_poll
        inputs    cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 496
        stack_net 0
    end
    core_call_dev_poll:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, locals(sv: u64), align 16
                invoke core_drain_dev_teardowns
                // Poll hardware UART RX under ipc_lock(5) so Port waiters on H_CONSOLE wake promptly!
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                mem64[stack + frame.sv] = r0
                invoke core_console_poll_rx_ipc_locked
                addr @a0, ipc_lock
                a1 = mem64[stack + frame.sv]
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                addr @t0, dev_cb_ptr
                t1 = mem64[t0]
                if t1 ~= 0 then
                    t0 = mem64[t1 + 8]
                    if t0 ~= 0 then
                        if_arch x86
                            call @t0            // advise:contract lt.cb_dev_poll_fn
                        elseif_arch aarch64
                            blr @t0             // advise:contract lt.cb_dev_poll_fn
                        end
                    end
                end
            end
            ret
        end

    // core_cur_proc_job_idx(cpu) -> (ret0=proc_idx, ret1=job_idx)
    align 4
    contract core_cur_proc_job_idx
        inputs    cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 32
        stack_net 0
    end
    core_cur_proc_job_idx:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                invoke core_cur_proc_idx
                t0 = r0
                movi @t1, st.ProcObj.SIZE
                t0 *= t1
                addr @t1, procs_pool
                t0 += t1
                r1:32 = mem32[t0 + st.ProcObj.job_idx]
            end
            ret
        end

    // core_handle_resolve_cur(arg0=h, arg1=req_kind, arg2=req_rights, cpu) -> (ret0=obj_idx, ret1=err)
    align 4
    contract core_handle_resolve_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_handle_resolve_cur:
        do
            let in_h @ abi.arg0, in_k @ abi.arg1, in_r @ abi.arg2
            let h @ abi.s0, rk @ abi.s1, rr @ abi.s2, saved @ abi.s3, oidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                h = in_h
                rk = in_k
                rr = in_r
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := h
                a2 := rk
                a3 := rr
                invoke core_handle_resolve_locked
                oidx := r0
                mem64[stack + frame.err_s] = r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := oidx
                r1 = mem64[stack + frame.err_s]
            end
            ret
        end

    // core_handle_alloc_cur(arg0=obj_kind, arg1=obj_idx, arg2=rights, cpu) -> (ret0=handle, ret1=err)
    align 4
    contract core_handle_alloc_cur
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_handle_alloc_cur:
        do
            let in_k @ abi.arg0, in_i @ abi.arg1, in_r @ abi.arg2
            let ok @ abi.s0, oi @ abi.s1, rt @ abi.s2, saved @ abi.s3, out_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                ok = in_k
                oi = in_i
                rt = in_r
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                invoke core_cur_proc_idx
                a0 := r0
                a1 := ok
                a2 := oi
                a3 := rt
                invoke core_handle_alloc_locked
                out_h := r0
                mem64[stack + frame.err_s] = r1

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := out_h
                r1 = mem64[stack + frame.err_s]
            end
            ret
        end

    // core_vmo_inspect(arg0=vmo_idx) -> (ret0=pages_pa_va, ret1=page_count)
    align 4
    contract core_vmo_inspect
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    core_vmo_inspect:
        do
            let vidx @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if vidx >=u st.MAX_VMOBJS then
                r0 = 0
                r1 = 0
                ret
            end
            t0 = vidx
            t0 <<= 6
            addr @r0, vmobjs_pool
            t0 += r0
            r0 = mem64[t0 + st.VmObjRec.pages_pa_va]
            r1 = mem64[t0 + st.VmObjRec.page_count]
            ret
        end

    // core_vmo_ref_inc(arg0=vmo_idx, cpu) — L4 helper: takes core_lock(1), increments VmObjRec.ref_count!
    // Caller MUST NOT hold dev_lock(2)!
    align 4
    contract core_vmo_ref_inc
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_ref_inc:
        do
            let in_v @ abi.arg0, vidx @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if in_v >=u st.MAX_VMOBJS then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                vidx = in_v
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                t0 = vidx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmObjRec.in_use]
                if t1:32 == 1 then
                    t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                    t1:32 += 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
            end
            ret
        end

    // core_vmo_ref_dec(arg0=vmo_idx, cpu) — L4 helper: takes core_lock(1), decrements VmObjRec.ref_count!
    // Caller MUST NOT hold dev_lock(2)!
    align 4
    contract core_vmo_ref_dec
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_vmo_ref_dec:
        do
            let in_v @ abi.arg0, vidx @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if in_v >=u st.MAX_VMOBJS then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                vidx = in_v
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                t0 = vidx
                t0 <<= 6
                addr @t1, vmobjs_pool
                t0 += t1
                t1:32 = mem32[t0 + st.VmObjRec.ref_count]
                if t1:32 ~= 0 then
                    t1:32 -= 1
                    mem32[t0 + st.VmObjRec.ref_count] = t1:32
                end

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
            end
            ret
        end

    // core_vmo_create_file_ro(arg0=job_idx, arg1=src_pa_va, arg2=npages, cpu) -> (ret0=vmo_idx, ret1=err)
    // Allocates a sealed read-only VMO_KIND_FILE_RO populated with page copies (for GFS file_as_vmo).
    align 4
    contract core_vmo_create_file_ro
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
    core_vmo_create_file_ro:
        do
            let in_j @ abi.arg0, in_src @ abi.arg1, in_np @ abi.arg2
            let jidx @ abi.s0, src @ abi.s1, np @ abi.s2, saved @ abi.s3, vidx @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(err_s: u64), align 16
                jidx = in_j
                src = in_src
                np = in_np
                addr @a0, core_lock
                a1 = lt.LOCK_RANK_JOB
                invoke lck.lock_take
                saved := r0

                a0 := jidx
                a1 = np
                a1 <<= typ.PAGE_SHIFT
                a2 = 0
                invoke core_vmo_create_locked
                vidx := r0
                mem64[stack + frame.err_s] = r1
                if r1 == err.OK then
                    // Copy bytes from src (np * 4096) if src != 0; else leave zeroed for caller to populate!
                    if src ~= 0 then
                        a0 := vidx
                        a1 = 0
                        a2 := src
                        a3 = np
                        a3 <<= typ.PAGE_SHIFT
                        invoke core_vmo_write_bytes_locked
                    end
                    t0 = vidx
                    t0 <<= 6
                    addr @t1, vmobjs_pool
                    t0 += t1
                    t1 = mm.VMO_KIND_FILE_RO
                    mem16[t0 + st.VmObjRec.kind] = t1
                end

                addr @a0, core_lock
                a1 := saved
                a2 = lt.LOCK_RANK_JOB
                invoke lck.lock_release
                r0 := vidx
                r1 = mem64[stack + frame.err_s]
            end
            ret
        end

    // core_port_reserve_credits(arg0=port_idx, arg1=credits, arg2=caller_req_id, cpu) -> (ret0=req_id, ret1=err)
    // Atomically validates CQ headroom (copy-mode or mapped SPSC ring!) & reserves credits under ipc_lock!
    align 4
    contract core_port_reserve_credits
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_port_reserve_credits:
        do
            let in_p @ abi.arg0, in_cr @ abi.arg1, in_rid @ abi.arg2
            let pidx @ abi.s0, cr @ abi.s1, rid @ abi.s2, saved @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                pidx = in_p
                cr = in_cr
                rid = in_rid

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := cr
                invoke core_port_cq_check_ipc_locked
                res := r0
                if res ~= err.OK then
                    rid = 0
                else
                    t0 = pidx
                    t0 <<= 6
                    addr @t1, ports_pool
                    t0 += t1
                    a1:32 = mem32[t0 + ipc.PortObj.cq_reserved]
                    a1:32 += cr:32
                    mem32[t0 + ipc.PortObj.cq_reserved] = a1:32
                    if rid == 0 then
                        rid = mem64[t0 + ipc.PortObj.next_req_id]
                        rid += 1
                        mem64[t0 + ipc.PortObj.next_req_id] = rid
                    end
                end

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                r0 := rid
                r1 := res
            end
            ret
        end

    // core_port_sq_begin(arg0=port_idx, arg1=out_u64x3, cpu) -> (ret0=pending, ret1=err)
    // Validates ownership (ProcObj.id), serializes same-Proc kickers (sq_busy), validates monotonic sq.head via Hydro!
    // On OK, writes out_u64x3[0]=sq_page0_va, [1]=sq_tail, [2]=sq_mask.
    align 4
    contract core_port_sq_begin
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    core_port_sq_begin:
        do
            let pidx @ abi.s0, outp @ abi.s1, saved @ abi.s2, pend @ abi.s3, res @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(uhead: u64, cur_pid: u64), align 16
                pidx = a0
                outp = a1
                pend = 0
                invoke core_cur_proc_idx
                movi @t1, st.ProcObj.SIZE
                r0 *= t1
                addr @t1, procs_pool
                r0 += t1
                t0 = mem64[r0 + st.ProcObj.id]
                mem64[stack + frame.cur_pid] = t0

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                t0 = pidx
                t0 <<= 6
                addr @t1, port_rings_pool
                t0 += t1
                a0:32 = mem32[t0 + PortRingState.attached]
                if a0:32 == 0 then
                    res = err.ERR_INVAL
                    goto .rel
                end
                a0 = mem64[t0 + PortRingState.sq_owner_proc_id]
                t1 = mem64[stack + frame.cur_pid]
                if a0 ~= t1 then
                    res = err.ERR_ACCESS
                    goto .rel
                end
                a0:32 = mem32[t0 + PortRingState.sq_busy]
                if a0:32 ~= 0 then
                    res = err.ERR_BUSY
                    goto .rel
                end
                t1 = mem64[t0 + PortRingState.sq_page0_va]
                a0:32 = mem32[t1 + ipc.PortRingHeader.head]
                if_arch aarch64
                    dmb ishld
                elseif_arch x86
                    lfence
                end
                mem64[stack + frame.uhead] = a0
                a1:32 = mem32[t0 + PortRingState.seen_sq_head]
                a2:32 = mem32[t0 + PortRingState.sq_tail]
                a3 = mem16[t0 + PortRingState.sq_cap]
                invoke rmath.ring_validate_sq_head
                pend := r0
                res := r1
                if res == err.OK then
                    t0 = pidx
                    t0 <<= 6
                    addr @t1, port_rings_pool
                    t0 += t1
                    t1 = mem64[stack + frame.uhead]
                    mem32[t0 + PortRingState.seen_sq_head] = t1:32
                    if pend ~= 0 then
                        t1 = 1
                        mem32[t0 + PortRingState.sq_busy] = t1:32
                        t1 = mem64[t0 + PortRingState.sq_page0_va]
                        mem64[outp + 0] = t1
                        t1:32 = mem32[t0 + PortRingState.sq_tail]
                        mem64[outp + 8] = t1
                        t1 = mem16[t0 + PortRingState.sq_mask]
                        mem64[outp + 16] = t1
                    end
                end
            .rel:
                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
                r0 := pend
                r1 := res
            end
            ret
        end

    // core_port_sq_end(arg0=port_idx, arg1=new_sq_tail, cpu)
    // Publishes consumer sq.tail with full release ordering (dmb ish on aarch64!) and clears sq_busy.
    align 4
    contract core_port_sq_end
        inputs    abi.arg0, abi.arg1, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    core_port_sq_end:
        do
            let pidx @ abi.s0, ntail @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                pidx = a0
                ntail = a1
                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                t0 = pidx
                t0 <<= 6
                addr @t1, port_rings_pool
                t0 += t1
                mem32[t0 + PortRingState.sq_tail] = ntail:32
                if_arch aarch64
                    dmb ish                             // Load(entry) -> Store(sq.tail) release!
                elseif_arch x86
                    sfence
                end
                t1 = mem64[t0 + PortRingState.sq_page0_va]
                mem32[t1 + ipc.PortRingHeader.tail] = ntail:32
                t1 = 0
                mem32[t0 + PortRingState.sq_busy] = t1:32

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            end
            ret
        end

    // core_port_post_reserved_ev(arg0=port_idx, arg1=ev_ptr, arg2=consume_resv, cpu)
    // Posts a 64B PortEvent into port_idx under ipc_lock, consumes 1 credit if consume_resv!=0, wakes waiters!
    align 4
    contract core_port_post_reserved_ev
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    core_port_post_reserved_ev:
        do
            let in_p @ abi.arg0, in_ev @ abi.arg1, in_cr @ abi.arg2
            let pidx @ abi.s0, evp @ abi.s1, cr @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                pidx = in_p
                evp = in_ev
                cr = in_cr

                addr @a0, ipc_lock
                a1 = lt.LOCK_RANK_PORT
                invoke lck.lock_take
                saved := r0

                a0 := pidx
                a1 := evp
                a2 := cr
                invoke core_port_push_ev_ipc_locked
                a0 := pidx
                invoke core_port_wake_waiters_ipc_locked

                addr @a0, ipc_lock
                a1 := saved
                a2 = lt.LOCK_RANK_PORT
                invoke lck.lock_release
            end
            ret
        end

    // core_port_notify_dev(arg0=obj_kind, arg1=obj_idx, arg2=sig_mask, cpu) — L4 device readiness signal
    align 4
    contract core_port_notify_dev
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 304
        stack_net 0
    end
    core_port_notify_dev:
        do
            frame save abi.lr, align 16
                invoke core_ipc_notify_locked
            end
            ret
        end
end
