// src/l0_abi/sys_types.asm — L0 ABI: Jobs, Procs, Threads, VmObj, VmSpace, Futex, Initrd & Callbacks (0 bytes emitted)
// Spec: docs/spec/01-architecture-and-objects.md, 03-memory-and-vmm.md, 04-arch-hal-traps-and-scheduling.md, 05-syscall-abi-ports-and-ipc.md

// ---- Scheduler & Quota Constants ----
QUANTUM_NS              = 4000000           // 4 ms preemption quantum
BASE_WEIGHT             = 100               // default Job CPU weight
STEAL_PROBES            = 4                 // max peer CPUs probed for work-stealing
FPU_STATE_BYTES         = 544               // 16B-aligned: 512 B FXSAVE (x64) / 528 B Q0..Q31+FPCR+FPSR (arm64)

MAX_JOBS                = 32
MAX_PROCS               = 32
MAX_THREADS             = 128
MAX_VMOBJS              = 128
MAX_VMSPACES            = 32
MAX_VMAS_PER_SPACE      = 32
MAX_HANDLES_PER_PROC    = 64
MAX_FUTEX_WAITERS       = 64

// ---- Thread States ----
THREAD_UNUSED           = 0
THREAD_RUNNABLE         = 1
THREAD_RUNNING          = 2
THREAD_BLOCKED          = 3
THREAD_DEAD             = 4

// ---- Process States ----
PROC_UNUSED             = 0
PROC_ALIVE              = 1
PROC_EXITED             = 2
PROC_FAULTED            = 3
PROC_SUSPENDED          = 4

// ---- Spawn & Grant Flags ----
GRANT_MOVE              = 1 << 0
SPAWN_SUSPENDED         = 1 << 0

// ---- Process Spawn Descriptor (64 bytes, frozen ABI) ----
struct ProcSpawnDesc, layout=c
    grants_ptr:     u64                     // +0x00  user VA of HandleGrant[grants_len]
    grants_len:     u32                     // +0x08  <= 64
    flags:          u32                     // +0x0C  SPAWN_SUSPENDED
    entry_arg:      u64                     // +0x10  opaque u64 delivered in arg0 at instruction 0
    stack_bytes:    u64                     // +0x18  initial user stack bytes (0 -> 64 KiB default)
    bootstrap_vmo:  u64                     // +0x20  optional RO VmObj handle (or 0)
    exception_port: u64                     // +0x28  optional Port handle (or 0)
    name_ptr:       u64                     // +0x30  UTF-8 diagnostic name
    name_len:       u32                     // +0x38  max 64
    pad:            u32                     // +0x3C  must be 0
end
assert ProcSpawnDesc.SIZE == 64

// ---- Initial Handle Grant (24 bytes, frozen ABI) ----
struct HandleGrant, layout=c
    src_handle:     u64                     // +0x00  Handle in caller table
    dst_slot:       u32                     // +0x08  deterministic slot in child table
    rights_mask:    u32                     // +0x0C  attenuation mask
    flags:          u32                     // +0x10  GRANT_MOVE or 0 (dup)
    pad:            u32                     // +0x14  must be 0
end
assert HandleGrant.SIZE == 24

// ---- Job Quota Descriptor (32 bytes, plain-English fields) ----
struct JobQuotaDesc, layout=c
    mem_limit:      u64                     // +0x00  max committed bytes (0 = keep current)
    cpu_weight:     u32                     // +0x08  relative Job CPU weight (0 = keep current; default 100)
    max_handles:    u32                     // +0x0C  max handles across job (0 = keep current)
    cpu_mask:       u64                     // +0x10  allowed logical CPU bitmask (0 = keep current; ~0 = all)
    flags:          u64                     // +0x18  reserved, must be 0
end
assert JobQuotaDesc.SIZE == 32

// ---- Per-Process Handle Table Slot (16 bytes) ----
struct HandleEntry, layout=c
    obj_kind:       u16                     // +0x00  OBJ_* (0 = empty)
    obj_idx:        u16                     // +0x02  index into object pool
    rights:         u32                     // +0x04  RIGHT_* bitmask
    gen:            u32                     // +0x08  slot generation (retired at 0xFFFFFFFF)
    pad:            u32                     // +0x0C
end
assert HandleEntry.SIZE == 16

// ---- Kernel Job Object (96 bytes) ----
struct JobObj, layout=c
    lock:           u64                     // +0x00  SpinLock
    id:             u64                     // +0x08  unique non-zero Job ID
    parent_idx:     i32                     // +0x10  parent Job index (-1 for root)
    in_use:         u32                     // +0x14  1=active, 2=killed
    mem_limit:      u64                     // +0x18  byte budget cap
    mem_committed:  u64                     // +0x20  currently charged bytes
    cpu_weight:     u32                     // +0x28  Job CPU weight (default 100)
    runnable_cnt:   u32                     // +0x2C  runnable thread count in this Job
    cpu_mask:       u64                     // +0x30  permitted logical CPU bitmask
    vruntime:       u64                     // +0x38  Job-fair weighted virtual runtime (ns)
    cpu_ns_total:   u64                     // +0x40  actual CPU time billed (ns)
    ref_count:      u32                     // +0x48
    pad:            u32                     // +0x4C
    reserved:       u8[16]                  // +0x50
end
assert JobObj.SIZE == 96

// ---- Kernel VmObj Object (64 bytes) ----
struct VmObjRec, layout=c
    lock:           u64                     // +0x00  SpinLock
    id:             u64                     // +0x08  unique non-zero VmObj ID
    owner_job_idx:  u32                     // +0x10  Job index charged for backing
    kind:           u16                     // +0x14  VMO_KIND_*
    flags:          u16                     // +0x16  VMO_F_*
    size_bytes:     u64                     // +0x18  PAGE_SIZE aligned byte size
    page_count:     u64                     // +0x20  number of 4 KiB pages
    pages_pa_va:    u64                     // +0x28  HHDM VA of u64[page_count] physical frame array
    map_count:      u32                     // +0x30  active mappings
    write_maps:     u32                     // +0x34  active writable mappings (must be 0 to seal exec)
    ref_count:      u32                     // +0x38
    in_use:         u32                     // +0x3C
end
assert VmObjRec.SIZE == 64

// ---- VMA Tracking Node inside VmSpace (48 bytes) ----
struct VmaNode, layout=c
    resv_start:     u64                     // +0x00  full reserved span start (includes low guard)
    resv_end:       u64                     // +0x08  full reserved span end (includes high guard)
    usable_start:   u64                     // +0x10  mapped usable start VA
    usable_end:     u64                     // +0x18  mapped usable end VA
    vmo_idx:        u32                     // +0x20  VmObj index (0xFFFFFFFF if reserve-only)
    prot:           u32                     // +0x24  VM_PROT_*
    vmo_off:        u64                     // +0x28  byte offset inside VmObj
end
assert VmaNode.SIZE == 48

// ---- Kernel VmSpace Object (64 bytes header; VmaNode array stored alongside) ----
struct VmSpaceRec, layout=c
    lock:           u64                     // +0x00  SpinLock
    id:             u64                     // +0x08  unique VmSpace ID
    root_pa:        u64                     // +0x10  CR3 (x64) or TTBR0_EL1 (arm64)
    asid:           u32                     // +0x18  ASID (1..255 on arm64)
    vma_count:      u32                     // +0x1C  active VMA count
    map_gen:        u64                     // +0x20  monotonic mapping generation (for futex recheck)
    next_va:        u64                     // +0x28  bump hint cursor for unhinted user mappings
    owner_job_idx:  u32                     // +0x30
    ref_count:      u32                     // +0x34
    in_use:         u32                     // +0x38
    pad:            u32                     // +0x3C
end
assert VmSpaceRec.SIZE == 64

// ---- Kernel Proc Object (160 bytes) ----
struct ProcObj, layout=c
    lock:           u64                     // +0x00  SpinLock
    id:             u64                     // +0x08  unique Proc ID (1 = keeper)
    job_idx:        u32                     // +0x10  owning Job index
    vmspace_idx:    u32                     // +0x14  owning VmSpace index
    state:          u32                     // +0x18  PROC_*
    live_threads:   u32                     // +0x1C  count of live threads
    fault_latched:  u32                     // +0x20  1 once FaultRecord is immutable
    ref_count:      u32                     // +0x24
    main_tid:       u32                     // +0x28  initial thread index
    pad0:           u32                     // +0x2C
    exit_waiters:   u64                     // +0x30  waiter count/flag for synchronous join
    fault_rec:      u8[64]                  // +0x38  immutable 64B FaultRecord
    name:           u8[40]                  // +0x78  NUL-terminated diagnostic name
end
assert ProcObj.SIZE == 160

// ---- Kernel Thread Object (192 bytes; FpuState stored in parallel 16B-aligned pool) ----
struct ThreadObj, layout=c
    id:             u64                     // +0x00  unique Thread ID
    proc_idx:       u32                     // +0x08  owning Proc index
    job_idx:        u32                     // +0x0C  cached owning Job index
    state:          u32                     // +0x10  THREAD_*
    home_cpu:       u32                     // +0x14  last/preferred CPU id
    kstack_slot:    u32                     // +0x18  VM_GUARD_BOTH slot index
    futex_result:   i32                     // +0x1C  OK / ERR_TIMED_OUT / ERR_FAULT on wake
    kstack_top:     u64                     // +0x20  top of 16 KiB guarded kernel stack
    saved_sp:       u64                     // +0x28  saved kernel RSP/SP for sched_switch_ctx
    user_pc:        u64                     // +0x30  initial user entry PC
    user_sp:        u64                     // +0x38  initial user stack pointer
    user_arg0:      u64                     // +0x40  initial user arg0
    user_tls:       u64                     // +0x48  IA32_FS_BASE / TPIDR_EL0
    fpu_va:         u64                     // +0x50  16B-aligned 544B FpuState buffer VA
    vruntime:       u64                     // +0x58  intra-job thread vruntime (ns)
    cpu_ns:         u64                     // +0x60  actual thread CPU time (ns)
    runq_next:      u64                     // +0x68  intrusive runqueue next *ThreadObj (or 0)
    runq_prev:      u64                     // +0x70  intrusive runqueue prev *ThreadObj (or 0)
    wake_deadline:  u64                     // +0x78  monotonic ns timeout (0 = infinite)
    futex_vmo_id:   u64                     // +0x80  parked VmObj ID
    futex_off:      u64                     // +0x88  parked byte offset
    futex_space_id: u64                     // +0x90  parked VmSpace ID (for vm_unmap ERR_FAULT)
    cpu_mask:       u64                     // +0x98  effective affinity mask
    is_user:        u32                     // +0xA0  1=user thread, 0=kernel/idle thread
    in_use:         u32                     // +0xA4
    reserved:       u8[24]                  // +0xA8
end
assert ThreadObj.SIZE == 192

// ---- GRD1 Simple Bare-Metal Initrd Archive Format (zero bloat, 4 KiB-aligned payloads) ----
GRD1_MAGIC              = 0x31445247        // "GRD1" LE

struct Grd1Header, layout=c
    magic:          u32                     // +0x00  GRD1_MAGIC
    version:        u32                     // +0x04  1
    entry_count:    u32                     // +0x08  number of files
    pad:            u32                     // +0x0C
    total_bytes:    u64                     // +0x10  total archive byte size
    reserved:       u64                     // +0x18
end
assert Grd1Header.SIZE == 32

struct Grd1Entry, layout=c
    name:           u8[32]                  // +0x00  NUL-terminated ASCII filename
    data_off:       u64                     // +0x20  4 KiB-aligned offset from archive start
    data_size:      u64                     // +0x28  exact byte size of file
end
assert Grd1Entry.SIZE == 48

// ---- Verified L1 -> L3/L5 Callback Contracts (zero unproven indirect calls under G0/G1!) ----
// cb_syscall_fn(arg0=sys_num, arg1=tf_ptr, cpu) -> (ret0=val, ret1=err)
if_arch aarch64
contract cb_syscall_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
    stack_max 1536
    stack_net 0
end
elseif_arch x86
contract cb_syscall_fn
    callback
    inputs    abi.arg0, abi.arg1, cpu
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1536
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
    stack_max 512
    stack_net 0
end
elseif_arch x86
contract cb_user_fault_fn
    callback
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, cpu
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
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

struct TrapCallbacks, layout=c
    on_syscall:     u64  // advise:callback cb_syscall_fn
    on_user_fault:  u64  // advise:callback cb_user_fault_fn
    on_sched_tick:  u64  // advise:callback cb_sched_tick_fn
    on_resched:     u64  // advise:callback cb_sched_tick_fn
end
assert TrapCallbacks.SIZE == 32
