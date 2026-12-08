// src/l3_core/smp_stress.asm — L3 Core: SMP Bring-Up, TLB Shootdown & 4-Core M3 Stress Suite
// Spec: docs/spec/02-boot-and-platform.md §4, 04-arch-hal-traps-and-scheduling.md §1–§5, 09-bringup-milestones-and-verification.md §3
// Plain-English API: smp_bringup_all, smp_online_count, smp_tlb_shootdown, test_smp_*

import "std/atomic.asm" as atom
import "l0/errors.asm" as err
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/sys_types.asm" as st
import "l1/cpu.asm" as cpu_hal
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l1/tlb.asm" as tlb
import "l1/lock.asm" as lck
import "l1/smp.asm" as smp_hal
import "l1/fpu.asm" as fpu_hal
import "l2/pmm.asm" as pmm
import "l2/vmm.asm" as vmm

if_arch x86
    bits 64
    SMP_IS_ARM64   = 0
    SMP_TLB_VEC    = tt.VEC_TLB_SHOOTDOWN_X64
    SMP_RESCHED_VEC = tt.VEC_RESCHED_X64
elseif_arch aarch64
    SMP_IS_ARM64   = 1
    SMP_TLB_VEC    = tt.SGI_TLB_SHOOTDOWN_A64
    SMP_RESCHED_VEC = tt.SGI_RESCHED_A64
end

SMP_MAX_BOOT_APS   = 63
WORK_LOCK_100K     = 1
WORK_PMM_MAG_100K  = 2
WORK_TLB_READ      = 3
WORK_PIN_TORTURE   = 4
WORK_ENTER_SCHED   = 5

region bss, nobits, align=64
    smp_online_cnt:     reserve u32
    smp_disc_aps:       reserve u32
    smp_use_hvc:        reserve u32
    smp_pad0:           reserve u32
    smp_bringup_us:     reserve u64
    tlb_shoot_lock:     reserve u8[lt.SpinLock.SIZE]
    align 64
    tlb_shoot_req:      reserve u8[lt.TlbShootdownReq.SIZE]
    align 64
    ap_hw_ids:          reserve u64[tt.MAX_CPUS]
    ap_kstack_tops:     reserve u64[tt.MAX_CPUS]
    ap_priv_vas:        reserve u64[tt.MAX_CPUS]
    ap_ack_flags:       reserve u64[tt.MAX_CPUS]
    // Shared M3 stress orchestration state
    align 64
    ap_work_cmd:        reserve u64
    ap_work_gen:        reserve u64
    ap_work_done:       reserve u32
    ap_work_errs:       reserve u32
    ap_sched_cb:        reserve u64
    stress_lock:        reserve u8[lt.SpinLock.SIZE]
    stress_counter:     reserve u64
    stress_test_va:     reserve u64
    stress_expect_val:  reserve u64
end

region text
    // smp_enter_scheduler(arg0=ap_sched_cb_va) — wake all online APs into M4 scheduler loop
    align 4
    contract smp_enter_scheduler
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 64
        stack_net 0
    end
    smp_enter_scheduler:
        do
            let cb @ abi.arg0, a0 @ abi.arg0, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, ap_sched_cb
                mem64[t0] = cb
                a0 = WORK_ENTER_SCHED
                invoke smp_run_ap_work
            end
            ret
        end

    // smp_online_count() -> ret0=online CPU count (1..MAX_CPUS)
    align 4
    contract smp_online_count
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, flags
        stack_max 16
        stack_net 0
    end
    smp_online_count:
        do
            let p @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, align 16
                addr @p, smp_online_cnt
                invoke atom.atomic_load_acq_u32
            end
            ret
        end

    // smp_tlb_shootdown(arg0=op, arg1=va, arg2=pages, cpu)
    // Serializes senders with IRQs ENABLED (lock_take_preempt) so peers spinning on the lock
    // still service incoming TLB_SHOOTDOWN IPIs (zero AB-BA deadlock!).
    align 4
    contract smp_tlb_shootdown
        inputs    abi.arg0, abi.arg1, abi.arg2, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    smp_tlb_shootdown:
        do
            let in_op @ abi.arg0, in_va @ abi.arg1, in_pgs @ abi.arg2
            let op @ abi.s0, va @ abi.s1, pgs @ abi.s2, target_gen @ abi.s3, online @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                op = in_op
                va = in_va
                pgs = in_pgs

                // Fast-path: flush local only when running single-CPU
                addr @a0, smp_online_cnt
                invoke atom.atomic_load_acq_u32
                online := r0
                if online <=u 1 then
                    if op == lt.TLB_OP_PAGE then
                        a0 := va
                        invoke tlb.tlb_flush_page
                    else
                        invoke vmm.vmm_get_kern_root_pa
                        a0 := r0
                        invoke tlb.tlb_switch_kernel_root
                    end
                    goto .done
                end

                // Acquire shootdown lock with IRQs ENABLED
                addr @a0, tlb_shoot_lock
                invoke lck.lock_take_preempt

                // Publish request payload then release-increment generation
                addr @t0, tlb_shoot_req
                mem64[t0 + lt.TlbShootdownReq.op] = op
                mem64[t0 + lt.TlbShootdownReq.va] = va
                mem64[t0 + lt.TlbShootdownReq.pages] = pgs
                target_gen = mem64[t0 + lt.TlbShootdownReq.gen]
                target_gen += 1
                a0 := t0
                a1 := target_gen
                invoke atom.atomic_store_rel_u64

                // Flush local CPU first (and on aarch64 broadcast inner-shareable TLBI)
                if op == lt.TLB_OP_PAGE then
                    a0 := va
                    invoke tlb.tlb_flush_page
                else
                    invoke vmm.vmm_get_kern_root_pa
                    a0 := r0
                    invoke tlb.tlb_switch_kernel_root
                end
                mem64[cpu + tt.CpuLocal.tlb_gen] = target_gen

                // Broadcast TLB_SHOOTDOWN IPI / SGI 0 to all other online CPUs
                a0 = SMP_TLB_VEC
                invoke timer.timer_send_ipi_all_others

                // Wait for every online peer i (0..online-1) to acknowledge target_gen
                op = 0
                while op <u online do
                    a0 := op
                    invoke cpu_hal.cpu_get_local
                    va := r0
                    t0:32 = mem32[va + tt.CpuLocal.online_flags]
                    t0:32 &= tt.CPU_FLAG_ONLINE
                    if t0:32 ~= 0 then
                    .wait_ack:
                        a0 = va
                        a0 += tt.CpuLocal.tlb_gen
                        invoke atom.atomic_load_acq_u64
                        if r0 <u target_gen then
                            invoke atom.cpu_relax
                            goto .wait_ack
                        end
                    end
                    op += 1
                end

                addr @a0, tlb_shoot_lock
                invoke lck.lock_release_preempt
            .done:
            end
            ret
        end

    // smp_run_ap_work(arg0=cmd) — dispatch a work phase to all APs (call before BSP does its share)
    align 4
    contract smp_run_ap_work
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    smp_run_ap_work:
        do
            let in_cmd @ abi.arg0, a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, align 16
                addr @t0, ap_work_cmd
                mem64[t0] = in_cmd
                addr @a0, ap_work_done
                a1 = 0
                invoke atom.atomic_store_rel_u32
                addr @a0, ap_work_errs
                a1 = 0
                invoke atom.atomic_store_rel_u32
                addr @a0, ap_work_gen
                a1 = mem64[a0]
                a1 += 1
                invoke atom.atomic_store_rel_u64
            end
            ret
        end

    // smp_wait_ap_work() -> ret0=ap_work_errs (waits until all online APs finish current phase)
    align 4
    contract smp_wait_ap_work
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    smp_wait_ap_work:
        do
            let need @ abi.s0, a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, abi.s0, align 16
                addr @a0, smp_online_cnt
                invoke atom.atomic_load_acq_u32
                need := r0
                if need >u 1 then
                    need -= 1
                .wait_w:
                    addr @a0, ap_work_done
                    invoke atom.atomic_load_acq_u32
                    if r0 <u need then
                        invoke atom.cpu_relax
                        goto .wait_w
                    end
                end
                addr @a0, ap_work_errs
                invoke atom.atomic_load_acq_u32
            end
            ret
        end

    // smp_do_lock_chunk(arg0=iters, cpu) — increment stress_counter `iters` times under stress_lock
    align 4
    contract smp_do_lock_chunk
        inputs    abi.arg0, cpu
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 96
        stack_net 0
    end
    smp_do_lock_chunk:
        do
            let in_n @ abi.arg0, n @ abi.s0, saved @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                n = in_n
                while n ~= 0 do
                    addr @a0, stress_lock
                    a1 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_take
                    saved := r0
                    addr @t0, stress_counter
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1
                    addr @a0, stress_lock
                    a1 := saved
                    a2 = lt.LOCK_RANK_RUNQUEUE
                    invoke lck.lock_release
                    n -= 1
                end
            end
            ret
        end

    // smp_do_pmm_mag_chunk(arg0=iters, cpu) -> ret0=OK(0) or error
    align 4
    contract smp_do_pmm_mag_chunk
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 224
        stack_net 0
    end
    smp_do_pmm_mag_chunk:
        do
            let in_n @ abi.arg0, n @ abi.s0, pa @ abi.s1, canary @ abi.s2, res @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                n = in_n
                res = err.OK
                canary:32 = mem32[cpu + tt.CpuLocal.cpu_id]
                canary += 0x100
                while n ~= 0 do
                    a0 = 0
                    a1 = 0
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        res := r1
                        break
                    end
                    pa := r0
                    movi @t0, typ.GROUDON_HHDM_BASE
                    t0 += pa
                    t1 = canary
                    t1 ~= n
                    mem64[t0] = t1
                    a0 = mem64[t0]
                    if a0 ~= t1 then
                        res = err.ERR_INVAL
                    end
                    a0 := pa
                    a1 = 0
                    invoke pmm.pmm_free_order
                    if r0 ~= err.OK then
                        res := r0
                        break
                    end
                    n -= 1
                end
                r0 := res
            end
            ret
        end

    // ap_entry_high(arg0=cpu_id) — higher-half AP entry on VM_GUARD_BOTH stack (noreturn)
    align 4
if_arch aarch64
    contract ap_entry_high
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 960
        stack_net 0
        noreturn
        raw_entry
    end
elseif_arch x86
    contract ap_entry_high
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.s0, abi.s1, abi.s2, abi.s3, abi.lr, cpu, flags
        stack_max 960
        stack_net 0
        noreturn
        raw_entry
    end
end
    ap_entry_high:
        do
            let in_cid @ abi.arg0
            let cid @ abi.s0, last_gen @ abi.s1, cmd @ abi.s2, t_err @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            // Ensure 16-byte stack alignment on entry (x86 jmp arrives aligned; arm64 br arrives aligned)
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                cid = in_cid
                last_gen = 0

                // On aarch64 disable temporary low TTBR0 walk (EPD0 = bit 7) immediately
                invoke smp_hal.smp_a64_disable_ttbr0

                // Enable G3 hardware hardening & install per-AP GDT/TSS/IST1..3, GS/TPIDR, r15/x28 pin
                invoke cpu_hal.cpu_enable_hardening
                addr @t0, ap_hw_ids
                a1 = mem64[t0 + cid * 8]
                addr @t0, ap_kstack_tops
                a2 = mem64[t0 + cid * 8]
                addr @t0, ap_priv_vas
                a3 = mem64[t0 + cid * 8]
                a0 := cid
                invoke cpu_hal.cpu_init_ap

                // Load shared IDT / VBAR_EL1, FPU, SYSCALL MSRs, and enable AP LAPIC / GICR+ICC
                invoke traps.traps_load_ap
                invoke fpu_hal.fpu_init_cpu
                invoke traps.traps_init_syscall
                addr @t0, ap_priv_vas
                a0 = mem64[t0 + cid * 8]
                invoke timer.timer_init_ap

                // Publish online status & ack AFTER interrupts can be serviced!
                a0 = cpu
                a0 += tt.CpuLocal.online_flags
                a1 = tt.CPU_FLAG_ONLINE
                invoke atom.atomic_store_rel_u32

                addr @a0, smp_online_cnt
                a1 = 1
                invoke atom.atomic_fetch_add_u32

                addr @a0, ap_ack_flags
                t0 = cid
                t0 <<= 3
                a0 += t0
                a1 = 2
                invoke atom.atomic_store_rel_u64

                invoke cpu_hal.irq_enable

                // Clean AP work loop (polls ap_work_gen while servicing timers & IPIs)
            .ap_loop:
                addr @a0, ap_work_gen
                invoke atom.atomic_load_acq_u64
                if r0 == last_gen then
                    invoke atom.cpu_relax
                    goto .ap_loop
                end
                last_gen := r0
                addr @t0, ap_work_cmd
                cmd = mem64[t0]
                t_err = err.OK

                if cmd == WORK_LOCK_100K then
                    movi @a0, 25000
                    invoke smp_do_lock_chunk
                elseif cmd == WORK_PMM_MAG_100K then
                    movi @a0, 25000
                    invoke smp_do_pmm_mag_chunk
                    t_err := r0
                elseif cmd == WORK_TLB_READ then
                    addr @t0, stress_test_va
                    t0 = mem64[t0]
                    t0 = mem64[t0]
                    addr @t1, stress_expect_val
                    t1 = mem64[t1]
                    if t0 ~= t1 then
                        t_err = err.ERR_INVAL
                    end
                elseif cmd == WORK_PIN_TORTURE then
                    a0 = 6
                    movi @a1, 0xdeadbeefcafebabe
                    invoke cpu_hal.cpu_torture_clobber_under_irq
                    t_err := r0
                elseif cmd == WORK_ENTER_SCHED then
                    addr @t0, ap_sched_cb
                    t0 = mem64[t0]
                    if t0 ~= 0 then
                        if_arch x86
                            call @t0 // advise:contract lt.cb_sched_tick_fn
                        elseif_arch aarch64
                            blr @t0 // advise:contract lt.cb_sched_tick_fn
                        end
                    end
                end

                if t_err ~= err.OK then
                    addr @a0, ap_work_errs
                    a1 = 1
                    invoke atom.atomic_fetch_add_u32
                end
                addr @a0, ap_work_done
                a1 = 1
                invoke atom.atomic_fetch_add_u32
                goto .ap_loop
            end
        end

    // smp_bringup_all(arg0=boot_va, cpu) -> ret0=online_cpu_count
    // Discovers secondary CPUs (ACPI MADT via temporary RO+NX fw window on x64; FDT /cpus or MADT GICC on arm64),
    // allocates per-AP VM_GUARD_BOTH kstacks & GDT/TSS/IST, starts all APs, tears down low trampolines cleanly.
    align 4
    contract smp_bringup_all
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 512
        stack_net 0
    end
    smp_bringup_all:
        do
            let in_boot @ abi.arg0
            let boot @ abi.s0, bsp_hw @ abi.s1, ap_cnt @ abi.s2, cid @ abi.s3, start_ns @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(rsdp_va: u64, sdt_va: u64, is_xsdt: u64, sdt_cnt: u64, madt_va: u64, idx: u64, p0: u64, p1: u64, p2: u64, p3: u64, root_pa: u64, deadline: u64), align 16
                boot = in_boot
                invoke timer.timer_now_ns
                start_ns := r0

                // Init shootdown mailbox, locks, and BSP online count = 1
                addr @a0, tlb_shoot_lock
                invoke lck.lock_init
                addr @a0, stress_lock
                invoke lck.lock_init
                addr @a0, tlb_shoot_req
                invoke traps.traps_set_tlb_req
                addr @a0, smp_online_cnt
                a1 = 1
                invoke atom.atomic_store_rel_u32
                addr @t0, smp_use_hvc
                t1 = mem64[boot + bi.GroudonBootInfo.flags]
                t1 &= bi.BOOT_FLAG_PSCI_HVC
                mem32[t0] = t1:32

                // Read live BSP hardware ID (LAPIC ID / MPIDR) and record in CpuLocal[0].hw_id
                invoke timer.timer_read_hw_id
                bsp_hw := r0
                mem32[cpu + tt.CpuLocal.hw_id] = bsp_hw:32
                addr @t0, ap_hw_ids
                mem64[t0] = bsp_hw
                ap_cnt = 0

                // ---- Step 1: Discover secondary APs ----
                t0 = SMP_IS_ARM64
                if t0 ~= 0 then
                    a0 = mem64[boot + bi.GroudonBootInfo.dtb_phys]
                    if a0 ~= 0 then
                        movi @t0, typ.GROUDON_HHDM_BASE
                        a0 += t0
                        a1 := bsp_hw
                        addr @a2, ap_hw_ids
                        a2 += 8                             // store APs at ap_hw_ids[1..]
                        a3 = SMP_MAX_BOOT_APS
                        invoke smp_hal.smp_parse_fdt_cpus
                        ap_cnt := r0
                        goto .disc_done
                    end
                end

                // ACPI RSDP -> XSDT/RSDT -> MADT ("APIC") using temporary RO+NX firmware mappings
                a0 = mem64[boot + bi.GroudonBootInfo.rsdp_phys]
                if a0 == 0 then
                    goto .disc_done
                end
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_map_fw_ro
                if r1 ~= err.OK then
                    goto .disc_done
                end
                mem64[stack + frame.rsdp_va] = r0
                a0 := r0
                invoke smp_hal.smp_parse_rsdp
                mem64[stack + frame.sdt_va] = r0            // temporarily hold sdt_pa across unmap
                mem64[stack + frame.is_xsdt] = r1
                a0 = mem64[stack + frame.rsdp_va]
                a1 = typ.PAGE_SIZE
                invoke vmm.vmm_unmap_fw_ro
                a0 = mem64[stack + frame.sdt_va]
                if a0 == 0 then
                    goto .disc_done
                end

                a1 = 8192
                invoke vmm.vmm_map_fw_ro
                if r1 ~= err.OK then
                    goto .disc_done
                end
                mem64[stack + frame.sdt_va] = r0
                a0 := r0
                a1 = mem64[stack + frame.is_xsdt]
                invoke smp_hal.smp_sdt_entry_count
                mem64[stack + frame.sdt_cnt] = r0
                t0 = 0
                mem64[stack + frame.idx] = t0
                t1 = mem64[stack + frame.sdt_cnt]
                while t0 <u t1 do
                    a0 = mem64[stack + frame.sdt_va]
                    a1 = mem64[stack + frame.is_xsdt]
                    a2 := t0
                    invoke smp_hal.smp_sdt_get_entry
                    if r0 ~= 0 then
                        a0 := r0
                        a1 = 8192
                        invoke vmm.vmm_map_fw_ro
                        if r1 == err.OK then
                            mem64[stack + frame.madt_va] = r0
                            t0:32 = mem32[r0]
                            movi @t1, 0x43495041            // "APIC"
                            if t0:32 == t1:32 then
                                a0 := r0
                                a1 := bsp_hw
                                addr @a2, ap_hw_ids
                                a2 += 8
                                a3 = SMP_MAX_BOOT_APS
                                invoke smp_hal.smp_parse_madt
                                ap_cnt := r0
                                a0 = mem64[stack + frame.madt_va]
                                a1 = 8192
                                invoke vmm.vmm_unmap_fw_ro
                                break
                            end
                            a0 = mem64[stack + frame.madt_va]
                            a1 = 8192
                            invoke vmm.vmm_unmap_fw_ro
                        end
                    end
                    t0 = mem64[stack + frame.idx]
                    t0 += 1
                    mem64[stack + frame.idx] = t0
                    t1 = mem64[stack + frame.sdt_cnt]
                end
                a0 = mem64[stack + frame.sdt_va]
                a1 = 8192
                invoke vmm.vmm_unmap_fw_ro

            .disc_done:
                addr @t0, smp_disc_aps
                mem32[t0] = ap_cnt:32
                if ap_cnt == 0 then
                    goto .done_bringup
                end

                // ---- Step 2: Allocate per-AP VM_GUARD_BOTH kstacks & private GDT/TSS/IST (or GICR VA) ----
                invoke vmm.vmm_get_kern_root_pa
                mem64[stack + frame.root_pa] = r0

                cid = 1
                while cid <=u ap_cnt do
                    // Allocate 4 order-0 pages from kernel reserve for VM_GUARD_BOTH stack slot `cid`
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p0] = r0
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p1] = r0
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p2] = r0
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p3] = r0

                    a0 := cid
                    a1 = mem64[stack + frame.p0]
                    a2 = mem64[stack + frame.p1]
                    a3 = mem64[stack + frame.p2]
                    a4 = mem64[stack + frame.p3]
                    invoke vmm.vmm_map_kstack_slot
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    addr @t0, ap_kstack_tops
                    mem64[t0 + cid * 8] = r0

                    t0 = SMP_IS_ARM64
                    if t0 == 0 then
                        // x86_64: allocate order-2 (4 contiguous pages = 16 KiB) for per-AP GDT/TSS/IST1..3
                        a0 = 2
                        a1 = 1
                        invoke pmm.pmm_alloc_order
                        if r1 ~= err.OK then
                            goto .done_bringup
                        end
                        movi @t0, typ.GROUDON_HHDM_BASE
                        r0 += t0
                        addr @t0, ap_priv_vas
                        mem64[t0 + cid * 8] = r0
                    else
                        // aarch64: map AP's own 128 KiB GICR redistributor frame (0x080a0000 + cid * 0x20000)
                        movi @a0, 0x080a0000
                        t0 = cid
                        t0 <<= 17                           // * 0x20000
                        a0 += t0
                        movi @a1, 0x20000
                        a2 = typ.MEM_ATTR_UC
                        invoke vmm.vmm_map_mmio
                        if r1 ~= err.OK then
                            goto .done_bringup
                        end
                        addr @t0, ap_priv_vas
                        mem64[t0 + cid * 8] = r0
                    end
                    cid += 1
                end

                // ---- Step 3: Prepare AP trampoline & start each AP sequentially ----
                t0 = SMP_IS_ARM64
                if t0 == 0 then
                    // Copy 16->32->64 trampoline to HHDM + 0x8000 and map identity VA 0x8000 -> PA 0x8000 RX
                    movi @a0, typ.GROUDON_HHDM_BASE + smp_hal.AP_TRAMP_PA_X64
                    invoke smp_hal.smp_copy_x64_trampoline
                    movi @a0, smp_hal.AP_TRAMP_PA_X64
                    invoke vmm.vmm_map_low_tramp
                    if r0 ~= err.OK then
                        goto .done_bringup
                    end

                    cid = 1
                    while cid <=u ap_cnt do
                        // Populate ApBootInfo mailbox at HHDM + 0x8200
                        movi @t0, typ.GROUDON_HHDM_BASE + smp_hal.AP_MBOX_PA_X64
                        mem64[t0 + lt.ApBootInfo.cpu_id] = cid
                        addr @t1, ap_hw_ids
                        a1 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.hw_id] = a1
                        a2 = mem64[stack + frame.root_pa]
                        mem64[t0 + lt.ApBootInfo.root_hi_pa] = a2
                        a2 = 0
                        mem64[t0 + lt.ApBootInfo.root_lo_pa] = a2
                        addr @t1, ap_kstack_tops
                        a2 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.kstack_top] = a2
                        a0 := cid
                        invoke cpu_hal.cpu_get_local
                        movi @t0, typ.GROUDON_HHDM_BASE + smp_hal.AP_MBOX_PA_X64
                        mem64[t0 + lt.ApBootInfo.cpu_local_va] = r0
                        addr @a2, ap_entry_high
                        mem64[t0 + lt.ApBootInfo.entry_va] = a2
                        a2 = 0
                        mem64[t0 + lt.ApBootInfo.ack_flag] = a2
                        invoke atom.fence_release

                        // Clear ap_ack_flags[cid]
                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        a1 = 0
                        invoke atom.atomic_store_rel_u64

                        // INIT -> 10 ms -> SIPI #1 -> 200 us -> optional SIPI #2
                        addr @t1, ap_hw_ids
                        a0 = mem64[t1 + cid * 8]
                        invoke timer.timer_send_init
                        movi @a0, 10000
                        invoke timer.timer_busy_wait_us

                        addr @t1, ap_hw_ids
                        a0 = mem64[t1 + cid * 8]
                        a1 = smp_hal.AP_SIPI_VEC_X64
                        invoke timer.timer_send_sipi
                        a0 = 200
                        invoke timer.timer_busy_wait_us

                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        invoke atom.atomic_load_acq_u64
                        if r0 <u 2 then
                            addr @t1, ap_hw_ids
                            a0 = mem64[t1 + cid * 8]
                            a1 = smp_hal.AP_SIPI_VEC_X64
                            invoke timer.timer_send_sipi
                        end

                        // Wait up to 100 ms for AP to report ack_flag == 2 (online + IPI ready)
                        invoke timer.timer_now_ns
                        movi @t0, 100000000
                        r0 += t0
                        mem64[stack + frame.deadline] = r0
                    .wait_x64_ap:
                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        invoke atom.atomic_load_acq_u64
                        if r0 >=u 2 then
                            goto .next_x64_ap
                        end
                        invoke timer.timer_now_ns
                        t0 = mem64[stack + frame.deadline]
                        if r0 <u t0 then
                            invoke atom.cpu_relax
                            goto .wait_x64_ap
                        end
                    .next_x64_ap:
                        cid += 1
                    end

                    // Teardown: clear PML4[0] = 0 and broadcast global TLB shootdown across all online CPUs!
                    invoke vmm.vmm_unmap_low_tramp
                    a0 = lt.TLB_OP_ALL
                    a1 = 0
                    a2 = 0
                    invoke smp_tlb_shootdown
                else
                    // aarch64: build temporary 4-page identity TTBR0 for ap_trampoline_a64 PA and invoke PSCI CPU_ON
                    invoke smp_hal.smp_a64_tramp_va
                    movi @t0, typ.GROUDON_KERNEL_VBASE
                    r0 -= t0
                    t0 = mem64[boot + bi.GroudonBootInfo.kernel_phys_base]
                    r0 += t0
                    mem64[stack + frame.madt_va] = r0       // tramp_pa

                    // Allocate 4 pages for identity TTBR0 (L0..L3) + 1 page for ApBootInfo mailbox
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p0] = r0            // ttbr0_l0
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p1] = r0            // ttbr0_l1
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p2] = r0            // ttbr0_l2
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.p3] = r0            // ttbr0_l3
                    a0 = 0
                    a1 = 1
                    invoke pmm.pmm_alloc_order
                    if r1 ~= err.OK then
                        goto .done_bringup
                    end
                    mem64[stack + frame.rsdp_va] = r0       // mbox_pa

                    // Zero all 4 PT pages and wire 1 identity RX leaf for tramp_pa
                    movi @t1, typ.GROUDON_HHDM_BASE
                    movi @a2, typ.PAGE_SIZE
                    a0 = mem64[stack + frame.p0]
                    a0 += t1
                    a1 = 0
                    t0 = 0
                    while a1 <u a2 do
                        mem64[a0 + a1] = t0
                        a1 += 8
                    end
                    a0 = mem64[stack + frame.p1]
                    a0 += t1
                    a1 = 0
                    while a1 <u a2 do
                        mem64[a0 + a1] = t0
                        a1 += 8
                    end
                    a0 = mem64[stack + frame.p2]
                    a0 += t1
                    a1 = 0
                    while a1 <u a2 do
                        mem64[a0 + a1] = t0
                        a1 += 8
                    end
                    a0 = mem64[stack + frame.p3]
                    a0 += t1
                    a1 = 0
                    while a1 <u a2 do
                        mem64[a0 + a1] = t0
                        a1 += 8
                    end

                    a2 = mem64[stack + frame.madt_va]       // tramp_pa
                    a0 = a2
                    a0 >>= 39
                    a0 &= 0x1ff
                    a1 = mem64[stack + frame.p0]
                    a1 += t1
                    t0 = mem64[stack + frame.p1]
                    t0 |= 3
                    mem64[a1 + a0 * 8] = t0

                    a0 = a2
                    a0 >>= 30
                    a0 &= 0x1ff
                    a1 = mem64[stack + frame.p1]
                    a1 += t1
                    t0 = mem64[stack + frame.p2]
                    t0 |= 3
                    mem64[a1 + a0 * 8] = t0

                    a0 = a2
                    a0 >>= 21
                    a0 &= 0x1ff
                    a1 = mem64[stack + frame.p2]
                    a1 += t1
                    t0 = mem64[stack + frame.p3]
                    t0 |= 3
                    mem64[a1 + a0 * 8] = t0

                    a0 = a2
                    a0 >>= 12
                    a0 &= 0x1ff
                    a1 = mem64[stack + frame.p3]
                    a1 += t1
                    movi @t0, typ.PAGE_MASK
                    a2 &= t0
                    movi @t0, 0x0040000000000783            // UXN | AF | SH_IS | AP_RO | PAGE
                    a2 |= t0
                    mem64[a1 + a0 * 8] = a2

                    // Clean PT pages to PoC for MMU-off APs
                    a0 = mem64[stack + frame.p0]
                    a0 += t1
                    a1 = typ.PAGE_SIZE
                    invoke smp_hal.smp_a64_clean_poc
                    a0 = mem64[stack + frame.p1]
                    a0 += t1
                    a1 = typ.PAGE_SIZE
                    invoke smp_hal.smp_a64_clean_poc
                    a0 = mem64[stack + frame.p2]
                    a0 += t1
                    a1 = typ.PAGE_SIZE
                    invoke smp_hal.smp_a64_clean_poc
                    a0 = mem64[stack + frame.p3]
                    a0 += t1
                    a1 = typ.PAGE_SIZE
                    invoke smp_hal.smp_a64_clean_poc

                    cid = 1
                    while cid <=u ap_cnt do
                        movi @t0, typ.GROUDON_HHDM_BASE
                        t1 = mem64[stack + frame.rsdp_va]
                        t0 += t1
                        mem64[t0 + lt.ApBootInfo.cpu_id] = cid
                        addr @t1, ap_hw_ids
                        a1 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.hw_id] = a1
                        a2 = mem64[stack + frame.root_pa]
                        mem64[t0 + lt.ApBootInfo.root_hi_pa] = a2
                        a2 = mem64[stack + frame.p0]
                        mem64[t0 + lt.ApBootInfo.root_lo_pa] = a2
                        addr @t1, ap_kstack_tops
                        a2 = mem64[t1 + cid * 8]
                        mem64[t0 + lt.ApBootInfo.kstack_top] = a2
                        addr @a2, ap_entry_high
                        mem64[t0 + lt.ApBootInfo.entry_va] = a2
                        a0 := t0
                        a1 = lt.ApBootInfo.SIZE
                        invoke smp_hal.smp_a64_clean_poc

                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        a1 = 0
                        invoke atom.atomic_store_rel_u64

                        addr @t1, ap_hw_ids
                        a0 = mem64[t1 + cid * 8]
                        a1 = mem64[stack + frame.madt_va]
                        a2 = mem64[stack + frame.rsdp_va]
                        addr @t0, smp_use_hvc
                        a3:32 = mem32[t0]
                        invoke smp_hal.smp_psci_cpu_on

                        invoke timer.timer_now_ns
                        movi @t0, 100000000
                        r0 += t0
                        mem64[stack + frame.deadline] = r0
                    .wait_a64_ap:
                        addr @a0, ap_ack_flags
                        t0 = cid
                        t0 <<= 3
                        a0 += t0
                        invoke atom.atomic_load_acq_u64
                        if r0 >=u 2 then
                            goto .next_a64_ap
                        end
                        invoke timer.timer_now_ns
                        t0 = mem64[stack + frame.deadline]
                        if r0 <u t0 then
                            invoke atom.cpu_relax
                            goto .wait_a64_ap
                        end
                    .next_a64_ap:
                        cid += 1
                    end
                end

            .done_bringup:
                invoke timer.timer_now_ns
                r0 -= start_ns
                t0 = 1000
                // rough us via >> 10 (~1.024 us, avoids div)
                r0 >>= 10
                addr @t0, smp_bringup_us
                mem64[t0] = r0
                addr @a0, smp_online_cnt
                invoke atom.atomic_load_acq_u32
            end
            ret
        end

    // ---- M3 Test 1: All 4 CPUs Online <= 500 ms + G3 Audit (PML4[0] == 0) ----
    align 4
    contract test_smp_online_and_g3
        inputs    abi.arg0, cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 256
        stack_net 0
    end
    test_smp_online_and_g3:
        do
            let in_boot @ abi.arg0, boot @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
                boot = in_boot
                invoke smp_online_count
                n := r0
                if n <u 4 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                addr @t0, smp_bringup_us
                t0 = mem64[t0]
                movi @a0, 500000                            // <= 500 ms ceiling
                if t0 >u a0 then
                    r0 = err.ERR_TIMED_OUT
                    goto .done
                end
                // Verify G3 W^X, RAM-only HHDM, and PML4[0] == 0 after AP trampoline teardown
                a0 := boot
                invoke vmm.vmm_audit_wx_and_hhdm
            .done:
            end
            ret
        end

    // ---- M3 Test 2: 100k Cross-CPU Ticket SpinLock Stress + Lock-Order Inversion Check ----
    align 4
    contract test_spinlock_100k_and_order
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 160
        stack_net 0
    end
    test_spinlock_100k_and_order:
        do
            let saved @ abi.s0, online @ abi.s1, res @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                invoke smp_online_count
                online := r0
                addr @t0, stress_counter
                a0 = 0
                mem64[t0] = a0

                // Launch 25,000 increments on every AP + 25,000 on BSP = 100,000 total on -smp 4
                a0 = WORK_LOCK_100K
                invoke smp_run_ap_work
                movi @a0, 25000
                invoke smp_do_lock_chunk
                invoke smp_wait_ap_work
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                movi @t0, 25000
                t0 *= online
                addr @a0, stress_counter
                a0 = mem64[a0]
                if a0 ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Verify lock-order verifier rejects rank inversion (hold RUNQUEUE(7), test VMSPACE(3) -> ERR_BUSY)
                addr @a0, stress_lock
                a1 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_take
                saved := r0
                a0 = lt.LOCK_RANK_VMSPACE
                invoke lck.lock_check_order_only
                res := r0
                addr @a0, stress_lock
                a1 := saved
                a2 = lt.LOCK_RANK_RUNQUEUE
                invoke lck.lock_release
                t0 = err.ERR_BUSY
                if res ~= t0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- M3 Test 3: 100k Cross-CPU Per-CPU Page Magazine Stress + Exact Page Conservation ----
    align 4
    contract test_pmm_magazine_smp_100k
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 288
        stack_net 0
    end
    test_pmm_magazine_smp_100k:
        do
            let free0 @ abi.s0, bsp_err @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                invoke pmm.pmm_stats
                free0 := r0

                a0 = WORK_PMM_MAG_100K
                invoke smp_run_ap_work
                movi @a0, 25000
                invoke smp_do_pmm_mag_chunk
                bsp_err := r0
                invoke smp_wait_ap_work
                if bsp_err ~= err.OK then
                    r0 := bsp_err
                    goto .done
                end
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Exact page conservation across buddy + all 4 per-CPU magazines!
                invoke pmm.pmm_stats
                if r0 ~= free0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                r0 = err.OK
            .done:
            end
            ret
        end

    // ---- M3 Test 4: Live 4-CPU TLB Shootdown Coherency + RESCHED IPI Delivery ----
    align 4
    contract test_tlb_shootdown_and_resched_ipi
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 320
        stack_net 0
    end
    test_tlb_shootdown_and_resched_ipi:
        do
            let pa_a @ abi.s0, pa_b @ abi.s1, test_va @ abi.s2, res @ abi.s3, online @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                res = err.ERR_INVAL
                invoke smp_online_count
                online := r0
                movi @test_va, typ.GROUDON_VMALLOC_BASE + 0x200000
                addr @t0, stress_test_va
                mem64[t0] = test_va

                // Allocate 2 distinct backing pages A (0x1111...) and B (0x2222...)
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .done
                end
                pa_a := r0
                a0 = 0
                a1 = 1
                invoke pmm.pmm_alloc_order
                if r1 ~= err.OK then
                    goto .free_a
                end
                pa_b := r0

                movi @t0, typ.GROUDON_HHDM_BASE
                movi @t1, 0x1111222233334444
                mem64[t0 + pa_a] = t1
                movi @t1, 0x5555666677778888
                mem64[t0 + pa_b] = t1

                // 1. Map test_va -> pa_a and prime TLB on ALL 4 CPUs
                a0 := test_va
                a1 := pa_a
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                if r0 ~= err.OK then
                    goto .free_both
                end
                a0 = lt.TLB_OP_PAGE
                a1 := test_va
                a2 = 1
                invoke smp_tlb_shootdown

                movi @t0, 0x1111222233334444
                addr @t1, stress_expect_val
                mem64[t1] = t0
                a0 = WORK_TLB_READ
                invoke smp_run_ap_work
                invoke smp_wait_ap_work
                if r0 ~= 0 then
                    goto .unmap_out
                end

                // 2. Remap test_va -> pa_b + broadcast TLB_SHOOTDOWN; every AP MUST read new value!
                a0 := test_va
                a1 := pa_b
                a2 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                a3 = typ.MEM_ATTR_WB
                invoke vmm.vmm_map_page
                if r0 ~= err.OK then
                    goto .unmap_out
                end
                a0 = lt.TLB_OP_PAGE
                a1 := test_va
                a2 = 1
                invoke smp_tlb_shootdown

                movi @t0, 0x5555666677778888
                addr @t1, stress_expect_val
                mem64[t1] = t0
                a0 = WORK_TLB_READ
                invoke smp_run_ap_work
                invoke smp_wait_ap_work
                if r0 ~= 0 then
                    goto .unmap_out
                end

                // 3. Verify RESCHED IPI delivery across all APs
                a0 = SMP_RESCHED_VEC
                invoke timer.timer_send_ipi_all_others
                a0 = 1000
                invoke timer.timer_busy_wait_us
                a1 = 1
                while a1 <u online do
                    a0 := a1
                    invoke cpu_hal.cpu_get_local
                    t1:32 = mem32[r0 + tt.CpuLocal.need_resched]
                    if t1:32 == 0 then
                        goto .unmap_out
                    end
                    a1 += 1
                end
                res = err.OK

            .unmap_out:
                a0 := test_va
                invoke vmm.vmm_unmap_page
                a0 = lt.TLB_OP_PAGE
                a1 := test_va
                a2 = 1
                invoke smp_tlb_shootdown
            .free_both:
                a0 := pa_b
                a1 = 0
                invoke pmm.pmm_free_order
            .free_a:
                a0 := pa_a
                a1 = 0
                invoke pmm.pmm_free_order
            .done:
                r0 := res
            end
            ret
        end

    // ---- M3 Test 5: 4-CPU Deliberate r15/x28 Pin Clobber Under Live IPI & Timer Torture ----
    align 4
    contract test_pin_clobber_under_irq_4cpu
        inputs    cpu
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, cpu, flags
        stack_max 128
        stack_net 0
    end
    test_pin_clobber_under_irq_4cpu:
        do
            let i @ abi.s0, bsp_res @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, align 16
                // Launch torture on all 3 APs (each waits for >= 6 IRQs while r15/x28 is poisoned!)
                a0 = WORK_PIN_TORTURE
                invoke smp_run_ap_work

                // Hammer 12 RESCHED IPIs across all APs spaced by 200 us
                i = 12
                while i ~= 0 do
                    a0 = SMP_RESCHED_VEC
                    invoke timer.timer_send_ipi_all_others
                    a0 = 200
                    invoke timer.timer_busy_wait_us
                    i -= 1
                end

                invoke smp_wait_ap_work
                if r0 ~= 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                // Now run the same pin-clobber-under-IRQ torture on BSP using live 1 ms local timer IRQs
                invoke cpu_hal.irq_enable
                a0 = 1
                invoke timer.timer_arm_oneshot_ms
                a0 = 1
                movi @a1, 0xdeadbeefcafebabe
                invoke cpu_hal.cpu_torture_clobber_under_irq
                bsp_res := r0
                invoke cpu_hal.irq_disable
                r0 := bsp_res
            .done:
            end
            ret
        end
end
