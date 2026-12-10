// src/l0_abi/trap_types.asm — L0 ABI: CpuLocal, TrapFrames, ExFixupEntry, FaultRecord, ktest (0 bytes emitted)
// Spec: docs/spec/03-memory-and-vmm.md §5, 04-arch-hal-traps-and-scheduling.md §1–§6, 09-bringup-milestones-and-verification.md §5.1

MAX_CPUS                = 256

// ---- CpuLocal.online_flags ----
CPU_FLAG_ONLINE         = 1 << 0
CPU_FLAG_IDLE           = 1 << 1
CPU_FLAG_HALTED         = 1 << 2

// ---- TrapFrame Entry Kind Flags ----
TRAP_KIND_EXC           = 0
TRAP_KIND_IRQ           = 1
TRAP_KIND_SYSCALL       = 2

// ---- Kernel IPI Vectors (x86_64) & SGIs (aarch64) ----
VEC_TIMER_X64           = 32
VEC_EXT_BASE_X64        = 48
VEC_EXT_MAX_X64         = 127
VEC_PS2_KBD_X64         = 49
VEC_COM1_X64            = 52
VEC_PS2_AUX_X64         = 60
VEC_PCI_MSI_BASE_X64    = 64
VEC_TLB_SHOOTDOWN_X64   = 240
VEC_RESCHED_X64         = 241
VEC_PROC_HALT_X64       = 242
VEC_PANIC_HALT_X64      = 243
VEC_SPURIOUS_X64        = 255

SGI_TLB_SHOOTDOWN_A64   = 0
SGI_RESCHED_A64         = 1
SGI_PROC_HALT_A64       = 2
SGI_PANIC_HALT_A64      = 3
PPI_VTIMER_A64          = 27
SPI_PL011_A64           = 33
SPI_PCIE_BASE_A64       = 35

// ---- Per-CPU Control Block (256 bytes = 4 x 64 B cache lines) ----
struct CpuLocal, layout=c
    // Cache Line 0 (0x00..0x3F): Entry-hot trap/syscall slots & CPU identity
    self_va:           u64
    scratch_rsp:       u64
    kstack_top:        u64
    current_thread:    u64
    idle_thread:       u64
    cpu_id:            u32
    hw_id:             u32
    preempt_count:     u32
    irq_depth:         u32
    need_resched:      u32
    online_flags:      u32
    // Cache Line 1 (0x40..0x7F): Per-CPU magazines, TLB & timers
    page_mag_head:     u64
    page_mag_count:    u32
    tlb_pending:       u32
    slab_cache:        u64
    tlb_gen:           u64
    active_vmspace:    u64
    tick_count:        u64
    next_deadline_ns:  u64
    softwork_head:     u64
    // Cache Line 2 (0x80..0xBF): Isolated per-CPU runqueue
    runq_lock:         u64
    runq_head:         u64
    runq_tail:         u64
    runq_len:          u32
    steal_cursor:      u32
    runq_min_vruntime: u64
    slice_deadline_ns: u64
    ctx_switches:      u64
    irq_count:         u64
    // Cache Line 3 (0xC0..0xFF): Arch pointers & telemetry
    arch_tss_or_gicr:  u64
    arch_ist_stack:    u64
    syscall_count:     u64
    idle_ns:           u64
    reserved:          u8[32]
end
assert CpuLocal.SIZE == 256
assert CpuLocal.self_va == 0x00
assert CpuLocal.scratch_rsp == 0x08
assert CpuLocal.kstack_top == 0x10
assert CpuLocal.current_thread == 0x18
assert CpuLocal.cpu_id == 0x28
assert CpuLocal.hw_id == 0x2c
assert CpuLocal.preempt_count == 0x30
assert CpuLocal.irq_depth == 0x34
assert CpuLocal.online_flags == 0x3c
assert CpuLocal.tick_count == 0x68
assert CpuLocal.irq_count == 0xb8
assert CpuLocal.arch_tss_or_gicr == 0xc0
assert CpuLocal.arch_ist_stack == 0xc8

// ---- x86_64 TrapFrame (192 bytes, 16-byte aligned) ----
struct TrapFrameX64, layout=c
    r15:      u64
    r14:      u64
    r13:      u64
    r12:      u64
    rbp:      u64
    rbx:      u64
    r11:      u64
    r10:      u64
    r9:       u64
    r8:       u64
    rax:      u64
    rcx:      u64
    rdx:      u64
    rsi:      u64
    rdi:      u64
    cr2:      u64
    flags:    u64
    vector:   u64
    err_code: u64
    rip:      u64
    cs:       u64
    rflags:   u64
    rsp:      u64
    ss:       u64
end
assert TrapFrameX64.SIZE == 192
assert TrapFrameX64.r15 == 0x00
assert TrapFrameX64.rax == 0x50
assert TrapFrameX64.cr2 == 0x78
assert TrapFrameX64.flags == 0x80
assert TrapFrameX64.vector == 0x88
assert TrapFrameX64.err_code == 0x90
assert TrapFrameX64.rip == 0x98
assert TrapFrameX64.cs == 0xa0
assert TrapFrameX64.rflags == 0xa8
assert TrapFrameX64.rsp == 0xb0
assert TrapFrameX64.ss == 0xb8

// ---- AArch64 TrapFrame (304 bytes, 16-byte aligned) ----
struct TrapFrameArm64, layout=c
    x:        u64[31]
    sp_el0:   u64
    elr_el1:  u64
    spsr_el1: u64
    esr_el1:  u64
    far_el1:  u64
    irq_id:   u32
    flags:    u32
    pad:      u64
end
assert TrapFrameArm64.SIZE == 304
assert TrapFrameArm64.x == 0x00
assert TrapFrameArm64.sp_el0 == 0xf8
assert TrapFrameArm64.elr_el1 == 0x100
assert TrapFrameArm64.spsr_el1 == 0x108
assert TrapFrameArm64.esr_el1 == 0x110
assert TrapFrameArm64.far_el1 == 0x118
assert TrapFrameArm64.irq_id == 0x120
assert TrapFrameArm64.flags == 0x124

// ---- Audited User-Access Exception Fixup Entry (16 bytes) ----
struct ExFixupEntry, layout=c
    fault_pc: u64
    fixup_pc: u64
end
assert ExFixupEntry.SIZE == 16
assert ExFixupEntry.fault_pc == 0x00
assert ExFixupEntry.fixup_pc == 0x08

// ---- Arch-Neutral Fault / Exit Record (64 bytes) ----
FAULT_NONE             = 0
FAULT_PAGE_UNMAPPED    = 1
FAULT_PAGE_PERM        = 2
FAULT_GUARD_PAGE       = 3
FAULT_ILLEGAL_INSN     = 4
FAULT_ARITH            = 5
FAULT_ALIGN            = 6
FAULT_GENERAL          = 7
FAULT_KILLED           = 8
FAULT_PAGE_UNCOMMITTED = 9

struct FaultRecord, layout=c
    reason:       u32
    exit_status:  i32
    thread_id:    u64
    pc:           u64
    fault_addr:   u64
    arch_code:    u64
    timestamp_ns: u64
    sp:           u64
    reserved:     u64
end
assert FaultRecord.SIZE == 64

// ---- Static In-Kernel ktest Registry & Summary (32 bytes each) ----
KTEST_FLAG_SMP         = 1 << 0
KTEST_FLAG_FAULT       = 1 << 1

KTEST_SUITE_M0         = 0
KTEST_SUITE_M1         = 1
KTEST_SUITE_M2         = 2
KTEST_SUITE_M3         = 3
KTEST_SUITE_M4         = 4
KTEST_SUITE_M5         = 5
KTEST_SUITE_M6         = 6
KTEST_SUITE_M6A        = 7
KTEST_SUITE_M6B        = 8
KTEST_SUITE_M7         = 9

struct KtestCase, layout=c
    name_ptr:   u64
    fn_ptr:     u64
    name_len:   u32
    suite_id:   u16
    flags:      u16
    timeout_ms: u32
    pad:        u32
end
assert KtestCase.SIZE == 32
assert KtestCase.name_ptr == 0x00
assert KtestCase.fn_ptr == 0x08
assert KtestCase.name_len == 0x10
assert KtestCase.suite_id == 0x14

struct KtestSummary, layout=c
    total_run:  u32
    passed:     u32
    failed:     u32
    timed_out:  u32
    elapsed_us: u64
    exit_code:  u32
    pad:        u32
end
assert KtestSummary.SIZE == 32
assert KtestSummary.elapsed_us == 0x10
