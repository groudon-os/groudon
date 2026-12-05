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
