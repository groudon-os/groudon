// src/l0_abi/lock_types.asm — L0 ABI: Ticket SpinLock, Lock-Order Ranks, SMP Mailboxes (0 bytes emitted)
// Spec: docs/spec/04-arch-hal-traps-and-scheduling.md §5.1, 09-bringup-milestones-and-verification.md §1

// ---- Strict Global Lock-Order Hierarchy (ascending: acquire lower rank before higher) ----
LOCK_RANK_NONE       = 0
LOCK_RANK_JOB        = 1
LOCK_RANK_PROC       = 2
LOCK_RANK_VMSPACE    = 3
LOCK_RANK_VMOBJ      = 4
LOCK_RANK_PORT       = 5
LOCK_RANK_WAITQUEUE  = 6
LOCK_RANK_RUNQUEUE   = 7
LOCK_RANK_PHYS_ALLOC = 8
LOCK_RANK_CONSOLE    = 9
LOCK_ORDER_MAX_DEPTH = 16

// ---- Fair 8-byte Ticket SpinLock ----
struct SpinLock, layout=c
    next:    u32                            // +0x00  next ticket to dispense
    serving: u32                            // +0x04  currently serving ticket
end
assert SpinLock.SIZE == 8
assert SpinLock.next == 0
assert SpinLock.serving == 4

// ---- Per-AP Bootstrap Mailbox (64 bytes = 1 cache line) ----
struct ApBootInfo, layout=c
    cpu_id:       u64                       // +0x00  dense logical CPU id (1..MAX_CPUS-1)
    hw_id:        u64                       // +0x08  LAPIC ID (x64) or full MPIDR affinity (arm64)
    root_hi_pa:   u64                       // +0x10  CR3 (x64) or TTBR1_EL1 (arm64)
    root_lo_pa:   u64                       // +0x18  0 (x64) or identity TTBR0_EL1 (arm64)
    kstack_top:   u64                       // +0x20  VM_GUARD_BOTH AP kernel stack top VA
    cpu_local_va: u64                       // +0x28  &CpuLocal[cpu_id]
    entry_va:     u64                       // +0x30  higher-half ap_entry_high VA
    ack_flag:     u64                       // +0x38  0 -> 1 (high on stack) -> 2 (online + IPI ready)
end
assert ApBootInfo.SIZE == 64
assert ApBootInfo.cpu_id == 0x00
assert ApBootInfo.hw_id == 0x08
assert ApBootInfo.root_hi_pa == 0x10
assert ApBootInfo.root_lo_pa == 0x18
assert ApBootInfo.kstack_top == 0x20
assert ApBootInfo.cpu_local_va == 0x28
assert ApBootInfo.entry_va == 0x30
assert ApBootInfo.ack_flag == 0x38

// ---- Cross-CPU TLB Shootdown Request (32 bytes) ----
TLB_OP_PAGE   = 1
TLB_OP_ALL    = 2

struct TlbShootdownReq, layout=c
    gen:   u64                              // +0x00  monotonic shootdown generation
    op:    u64                              // +0x08  TLB_OP_PAGE or TLB_OP_ALL
    va:    u64                              // +0x10  target VA for TLB_OP_PAGE
    pages: u64                              // +0x18  page count (1..16; >16 promotes to TLB_OP_ALL)
end
assert TlbShootdownReq.SIZE == 32
assert TlbShootdownReq.gen == 0x00
assert TlbShootdownReq.op == 0x08
assert TlbShootdownReq.va == 0x10
assert TlbShootdownReq.pages == 0x18

// ---- Per-CPU Page Magazine Constants (Spec 03 §2) ----
PAGE_MAG_CAP   = 128
PAGE_MAG_BATCH = 32

// ---- Verified L3 -> L4 Device Callback Contracts ----
contract cb_dev_teardown_fn
    callback
    inputs    abi.arg0, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end
contract cb_dev_poll_fn
    callback
    inputs    cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end
contract cb_dev_handle_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end

// ---- Verified L1 -> L3/L5 Callback Contracts (zero unproven indirect calls under G0/G1!) ----
// cb_syscall_fn(arg0=sys_num, arg1=tf_ptr, cpu) -> (ret0=val, ret1=err)
if_arch aarch64
contract cb_syscall_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 1792
    stack_net 0
end
elseif_arch x86
contract cb_syscall_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 1792
    stack_net 0
end
end

// cb_user_fault_fn(arg0=reason, arg1=fault_addr, arg2=pc, arg3=sp, arg4=arch_code, cpu) -> noreturn or returns
if_arch aarch64
contract cb_user_fault_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 640
    stack_net 0
end
elseif_arch x86
contract cb_user_fault_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end
end

// cb_sched_tick_fn(cpu) — called from timer IRQ / need_resched exit to run Job-fair preemption
if_arch aarch64
contract cb_sched_tick_fn
    callback
    inputs    cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 512
    stack_net 0
end
elseif_arch x86
contract cb_sched_tick_fn
    callback
    inputs    cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end
end

// cb_ext_irq_fn(arg0=irq_vec_or_intid, cpu) — called from external hardware IRQ before EOI
contract cb_ext_irq_fn
    callback
    inputs    abi.arg0, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

struct TrapCallbacks, layout=c
    on_syscall:     u64  // advise:callback cb_syscall_fn
    on_user_fault:  u64  // advise:callback cb_user_fault_fn
    on_sched_tick:  u64  // advise:callback cb_sched_tick_fn
    on_resched:     u64  // advise:callback cb_sched_tick_fn
    on_ext_irq:     u64  // advise:callback cb_ext_irq_fn
end
assert TrapCallbacks.SIZE == 40
assert TrapCallbacks.on_ext_irq == 32

// ---- Verified L4 -> L4 Bare-Metal Hardware Driver Callback Contracts (via L5 HwDriversTable) ----
contract cb_hw_nvme_probe_fn
    callback
    inputs    abi.arg0, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end
contract cb_hw_nvme_rw_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end
contract cb_hw_nvme_flush_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 144
    stack_net 0
end
contract cb_hw_nvme_discard_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 176
    stack_net 0
end
contract cb_hw_nvme_irq_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end
contract cb_hw_xhci_probe_fn
    callback
    inputs    abi.arg0, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 368
    stack_net 0
end
contract cb_hw_xhci_irq_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end
contract cb_hw_xhci_poll_fn
    callback
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end
contract cb_hw_e1000e_probe_fn
    callback
    inputs    abi.arg0, cpu
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end
contract cb_hw_e1000e_mac_fn
    callback
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end
contract cb_hw_e1000e_tx_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end
contract cb_hw_e1000e_rx_fn
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end
contract cb_hw_e1000e_irq_fn
    callback
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, flags
    stack_max 16
    stack_net 0
end

struct HwDriversTable, layout=c
    nvme_probe:        u64  // +0x00 advise:callback cb_hw_nvme_probe_fn
    nvme_rw:           u64  // +0x08 advise:callback cb_hw_nvme_rw_fn
    nvme_flush:        u64  // +0x10 advise:callback cb_hw_nvme_flush_fn
    nvme_discard:      u64  // +0x18 advise:callback cb_hw_nvme_discard_fn
    nvme_handle_irq:   u64  // +0x20 advise:callback cb_hw_nvme_irq_fn
    xhci_probe:        u64  // +0x28 advise:callback cb_hw_xhci_probe_fn
    xhci_handle_irq:   u64  // +0x30 advise:callback cb_hw_xhci_irq_fn
    xhci_poll_report:  u64  // +0x38 advise:callback cb_hw_xhci_poll_fn
    e1000e_probe:      u64  // +0x40 advise:callback cb_hw_e1000e_probe_fn
    e1000e_get_mac:    u64  // +0x48 advise:callback cb_hw_e1000e_mac_fn
    e1000e_tx:         u64  // +0x50 advise:callback cb_hw_e1000e_tx_fn
    e1000e_rx_pop:     u64  // +0x58 advise:callback cb_hw_e1000e_rx_fn
    e1000e_handle_irq: u64  // +0x60 advise:callback cb_hw_e1000e_irq_fn
end
assert HwDriversTable.SIZE == 104
assert HwDriversTable.nvme_probe == 0x00
assert HwDriversTable.xhci_probe == 0x28
assert HwDriversTable.e1000e_probe == 0x40
assert HwDriversTable.e1000e_handle_irq == 0x60
