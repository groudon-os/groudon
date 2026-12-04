# 05 — Unified Syscall ABI, SysPage, Ports & IPC

> **Core Contract:** Groudon exposes one identical syscall table, error vocabulary, and binary layout across `x86_64` and `aarch64`, matching dispatch cost to workload via synchronous syscalls, unified `Port` async completions (with optional mapped SPSC SQ/CQ rings), and a zero-authority read-only `GroudonSysPage`—with zero POSIX signals, zero hidden kernel buffering, and zero kernel PTY/termios line discipline.

---

## 1. Three ABI Paths (Cost-Matched Dispatch)

| ABI Path | Typical Operations | Cost Profile | Authority & Safety Boundary |
| :--- | :--- | :--- | :--- |
| **1. Synchronous Syscall** | Handle ops, `vm_reserve`/`vm_commit`/`vm_map`/`vmobj_seal_exec`, `proc_spawn`, `thread_create`, nonblocking `ChannelEnd`/`ByteStream` ops, `futex_*`, `port_wait`/`port_submit_batch`, `dev_control` | ~100–250 cycles; immediate return | Enters ring 0 / EL1; validates capability handles & snapshots input structs before acting |
| **2. Async Submission → `Port` Completion** | File/block I/O, `fs_tx_commit`, GPU compute batches, display presents, NIC RX/TX queues (`06-display-input-and-gpu.md`, `07-storage-fs-and-networking.md`) | Amortized over batches; zero-syscall prep/drain in ring mode | `port_submit_batch` syscall on day 1; optional mapped SPSC SQ/CQ ring mode (`port_ring_attach`) |
| **3. Read-Only `GroudonSysPage`** | Monotonic clock read, `page_size`/`page_shift`, `cpu_count`, `arch_id`, `cpu_features` | ~5–15 cycles; zero syscalls | Mapped at `0x0000_7FFF_FFFF_0000` (64 KiB, User `RO` `NX`); pure read-only data, **zero authority** |

---

## 2. Unified Dual-Arch Syscall Register Binding & Kyogre Contracts

Syscall numbers, canonical error codes (`01-architecture-and-objects.md`), field widths, and struct binary layouts are **100% identical** on `x86_64` and `aarch64`.

| Binding | `x86_64` (`syscall`) | `aarch64` (`svc #0`) |
| :--- | :--- | :--- |
| **Syscall Number** | `rax` | `x8` |
| **Arguments `arg0..arg5`** | `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` | `x0`, `x1`, `x2`, `x3`, `x4`, `x5` |
| **Return Tuple `(ret0, ret1)`** | `(rax, rdx)` | `(x0, x1)` |
| **Kernel Clobbers** | `rcx`, `r11`, `RFLAGS` (all other GPRs preserved) | None beyond `x0`, `x1` (`x2..x30`, `sp_el0` preserved) |

- **Zero-Panic Dual-Return Tuple:** Every syscall returns `(value, OK)` (`ret1 == 0`) on success, or `(0, ERR_*)` (`ret1 < 0`, drawn strictly from the 18 canonical codes in `01-architecture-and-objects.md`) on failure—never panicking userspace or raising POSIX signals (`04-arch-hal-traps-and-scheduling.md`).
- **Explicit Partial-I/O Rule:** Streaming/batched syscalls (`stream_write`, `stream_read`, `port_submit_batch`, `port_wait`) either commit a non-empty prefix and return `(completed_count > 0, OK)` **or** commit nothing and return `(0, ERR_*)`—never `(n > 0, ERR_*)`. Any non-`OK` return guarantees **zero** partial side effect so retrying never duplicates work; atomic ops (`chan_send`, `proc_spawn`, `vm_map`, `handle_dup`) are strictly all-or-nothing.
- **Kyogre `contract` vs. Hostile Callers:** Published Kyogre `contract` declarations statically verify userspace wrapper register bindings and clobbers (`08-kyogre-toolchain-and-gaps.md`). The kernel still treats every caller as hostile: it re-validates all handles/rights/flags and snapshots all user descriptors via `copy_from_user` (`03-memory-and-vmm.md`) into kernel-private memory before acting (closing TOCTOU per `01-architecture-and-objects.md`).

---

## 3. Syscall Table v1 (`0x00..0x7F`, Grouped & Minimal)

Numbers `0x70..0x7F` and unused gaps inside each range are reserved and return `(0, ERR_UNSUPPORTED)`. All arguments fit in `arg0..arg5` (`<= 6` registers); only the 12 public object types (`01-architecture-and-objects.md`) appear as handles.

| Group | Num | Syscall & Arguments | Return `ret0` on `OK` / Required Rights & Notes |
| :--- | :---: | :--- | :--- |
| **Handles & Clock** (`0x00..0x0F`) | `0x00` | `handle_close(h)` | `0`; drops local slot & advances slot generation |
| | `0x01` | `handle_dup(h, rights_mask)` | New `Handle`; requires `RIGHT_DUP`, monotonic attenuation only |
| | `0x02` | `handle_inspect(h, info_ptr, info_len)` | Bytes written; requires `RIGHT_INSPECT` (type, rights, obj stats) |
| | `0x03` | `clock_monotonic()` | Monotonic `ns`; fallback when `GroudonSysPage` clock is unsafe |
| **Jobs, Procs & Threads** (`0x10..0x1F`) | `0x10` | `job_create(parent_job, flags)` | Child `Job` handle; requires `RIGHT_SPAWN` |
| | `0x11` | `job_set_quota(job, quota_desc_ptr)` | `0`; requires `RIGHT_CONTROL` (mem/DMA/handle/CPU budgets) |
| | `0x12` | `job_kill(job)` | `0`; requires `RIGHT_KILL`; recursive kill, nonblocking DMA teardown |
| | `0x13` | `proc_spawn(job, image_vmo, desc_ptr)` | Child `Proc` handle; `RIGHT_SPAWN` + `RIGHT_READ\|EXEC` (`01`) |
| | `0x14` | `proc_exit(status)` | Never returns; latches `FAULT_NONE` + `exit_status` (`04`) |
| | `0x15` | `proc_kill(proc)` | `0`; requires `RIGHT_KILL`; halts threads, latches `FAULT_KILLED` |
| | `0x16` | `proc_fault_info(proc, out_ptr)` | `64` (`FaultRecord.SIZE`); `RIGHT_INSPECT`, non-destructive (`04`) |
| | `0x17` | `thread_create(proc, pc, sp, arg0, tls, flags)` | `Thread` handle; requires `RIGHT_SPAWN` on `Proc` |
| | `0x18` | `thread_exit()` | Never returns; terminates calling `Thread` |
| | `0x19` | `thread_yield()` | `0`; voluntary scheduler yield (`04-arch-hal-traps-and-scheduling.md`) |
| | `0x1A` | `futex_wait(addr, expected, deadline_ns)` | `0`; keyed on `(VmObj, offset)`, returns `ERR_AGAIN`/`ERR_TIMED_OUT` |
| | `0x1B` | `futex_wake(addr, max_count)` | Woken thread count; keyed on `(VmObj, offset)` (`04`) |
| **Memory & DMA** (`0x20..0x2F`) | `0x20` | `vmobj_create(job, size_bytes, flags)` | `VmObj` handle; dual-gate zero-overcommit admission (`03`) |
| | `0x21` | `vmobj_seal_exec(vmo)` | `0`; verifies zero writable aliases/DMA writes, sets `VMO_F_EXEC_SEALED` |
| | `0x22` | `vm_reserve(vmspace, va_hint, len, flags_ptr)` | Reserved base VA; requires `RIGHT_MAP`, charges VMA metadata only |
| | `0x23` | `vm_commit(vmspace, va, len, flags)` | `0`; requires `RIGHT_MAP`, commits reserved range (`ERR_QUOTA`/`ERR_OOM`) |
| | `0x24` | `vm_map(vmspace, vmo, off, len, va_hint, flags_ptr)` | Mapped usable base VA; supports atomic `VM_GUARD_BOTH` (`03`) |
| | `0x25` | `vm_unmap(vmspace, va, len)` | `0`; unmaps range & completes TLB shootdown (`03`) |
| | `0x26` | `dmabuf_create(dev, vmo, off, len, dir, out_ptr)` | `DmaBuf` handle; requires `RIGHT_DMA`, bills `job.dma_pinned_limit` |
| | `0x27` | `dmabuf_sync(dmabuf, offset, len, dir)` | `0`; CPU↔device cache clean/invalidate barrier (`03`) |
| **Ports & Async I/O** (`0x30..0x3F`) | `0x30` | `port_create(job, cq_capacity, flags)` | `Port` handle; bounds completion queue depth within `Job` quota |
| | `0x31` | `port_bind(port, target, signals, key, flags)` | `0`; requires `RIGHT_WAIT` on `target`, atomic level-check + register |
| | `0x32` | `port_timer(port, deadline_ns, key, flags)` | `req_id`; arms monotonic deadline on `Port` (replaces `timerfd`) |
| | `0x33` | `port_submit_batch(port, entries_ptr, count, flags)` | Accepted count (`0` entries = SQ ring doorbell kick); `ERR_AGAIN` if full |
| | `0x34` | `port_cancel(port, req_id, flags)` | `0` if cancel dispatched, else `ERR_NOT_FOUND` (races with completion) |
| | `0x35` | `port_wait(port, out_ptr, max_events, deadline_ns)` | Drained event count (`out_ptr==0` = mapped-CQ sleep wait) |
| | `0x36` | `port_ring_attach(port, sq_vmo, cq_vmo, flags)` | `0`; requires `RIGHT_CONTROL`, attaches SPSC SQ/CQ `VmObj` rings |
| **IPC** (`0x40..0x4F`) | `0x40` | `chan_create(job, max_msgs, flags, out_ends_ptr)` | `0`; writes `[end0, end1]` `ChannelEnd` pair |
| | `0x41` | `chan_send(chan, msg_desc_ptr)` | `0`; requires `RIGHT_WRITE`, atomic move-on-enqueue (`ERR_AGAIN` on full) |
| | `0x42` | `chan_recv(chan, msg_desc_ptr)` | Packed `(bytes_read \| (handles_read << 32))`; `RIGHT_READ` |
| | `0x43` | `stream_create(job, cap_bytes, flags, out_ends_ptr)` | `0`; writes `[rd_end, wr_end]` `ByteStream` pair (`4 KiB..1 MiB`) |
| | `0x44` | `stream_write(stream, buf_ptr, len)` | Bytes written (`> 0` on `OK`); `RIGHT_WRITE`, else `ERR_AGAIN`/`ERR_PEER_CLOSED` |
| | `0x45` | `stream_read(stream, buf_ptr, len)` | Bytes read (`0` + `OK` = clean EOF); `RIGHT_READ`, else `ERR_AGAIN` |
| | `0x46` | `stream_half_close(stream, flags)` | `0`; independent `STREAM_SHUT_WR` / `STREAM_SHUT_RD` |
| **Storage & FS** (`0x50..0x5F`) | `0x50` | `dir_open(base_dir, path_ptr, path_len, rights, flags)` | Child `Dir` handle; confined strictly beneath `base_dir` (`07`) |
| | `0x51` | `dir_list(dir, cursor, out_buf_ptr, buf_len)` | Bytes written; requires `RIGHT_ENUMERATE` (`07`) |
| | `0x52` | `file_open(base_dir, path_ptr, path_len, rights, flags)` | `File` handle; confined beneath `base_dir` (`07`) |
| | `0x53` | `file_stat(file, out_stat_ptr)` | `0`; requires `RIGHT_INSPECT` (size, version, extent attrs) |
| | `0x54` | `fs_tx_begin(dir, flags)` | Scoped `tx_id: u64` on `dir` (no new handle type); `RIGHT_WRITE` |
| | `0x55` | `fs_tx_stage(dir, tx_id, op_desc_ptr)` | `0`; stages CoW create/write/rename/unlink into `tx_id` (`07`) |
| | `0x56` | `fs_tx_commit(dir, tx_id, port, user_key, flags)` | `req_id`; async atomic durability commit → `PortEvent` (`RIGHT_FLUSH`) |
| | `0x57` | `fs_tx_abort(dir, tx_id)` | `0`; discards staged mutations cleanly |
| **Devices** (`0x60..0x6F`) | `0x60` | `dev_open(scope, id_ptr, id_len, rights, flags)` | Scoped `Device` handle (`scope` is granted `Device`/`Dir`, `06`) |
| | `0x61` | `dev_query(dev, info_kind, out_ptr, out_len)` | Bytes written; requires `RIGHT_INSPECT` |
| | `0x62` | `dev_control(dev, op, arg_ptr, arg_len)` | Op result; requires `RIGHT_CONTROL` (or `RIGHT_MODESET` for display) |
| | `0x63` | `dev_lease_acquire(dev, lease_desc_ptr)` | Lease epoch `u64`; requires `RIGHT_CONTROL`/`RIGHT_MODESET` (`06`) |
| | `0x64` | `dev_lease_revoke(dev, lease_epoch)` | `0`; bumps epoch, fails stale I/O with `ERR_DEVICE_LOST`, quiesces DMA |

---

## 4. Read-Only `GroudonSysPage` Contract

Every `VmSpace` maps the single kernel-owned `GroudonSysPage` at virtual address `0x0000_7FFF_FFFF_0000` inside a 64 KiB-aligned slot (`03-memory-and-vmm.md`, ready for future `16 KiB`/`64 KiB` AArch64 granules) with `User RO | NX | Normal-WB` permissions. It grants **zero authority** and holds immutable platform metadata on Cache Line 0 separated from the SeqLock-updated monotonic clock (`04-arch-hal-traps-and-scheduling.md`) on Cache Line 1.

```kyogre
const SYSPAGE_VA:                   u64 = 0x0000_7FFF_FFFF_0000
const SYSPAGE_MAGIC:                u64 = 0x47524F5553595331 // "GROUSYS1"
const SYSPAGE_CLOCK_USERSPACE_SAFE: u32 = 1 << 0             // invariant TSC / CNTVCT_EL0 safe

struct GroudonSysPage align 64 {
    // Cache Line 0 (0x00..0x3F): Immutable boot & topology metadata
    magic:           u64,    // +0x00  SYSPAGE_MAGIC
    abi_version:     u32,    // +0x08  1
    arch_id:         u32,    // +0x0C  1=x86_64, 2=aarch64
    page_size:       u32,    // +0x10  4096 (parameterized for 16K/64K granules)
    page_shift:      u32,    // +0x14  12
    cpu_count:       u32,    // +0x18  online logical CPUs
    _pad0:           u32,    // +0x1C  0
    cpu_features:    u64,    // +0x20  arch SIMD/crypto/ISA feature bitmask
    reserved0:       u8[24], // +0x28  zero-initialized pad to 0x40
    // Cache Line 1 (0x40..0x7F): SeqLock-guarded monotonic clock calibration
    clock_seq:       u32,    // +0x40  SeqLock (even = stable, odd = kernel updating)
    clock_flags:     u32,    // +0x44  bit 0 = SYSPAGE_CLOCK_USERSPACE_SAFE
    tsc_or_cnt_base: u64,    // +0x48  raw TSC / CNTVCT_EL0 at calibration epoch
    mono_base_ns:    u64,    // +0x50  monotonic nanoseconds at tsc_or_cnt_base
    clock_mult:      u32,    // +0x58  fixed-point multiplier
    clock_shift:     u32,    // +0x5C  fixed-point right shift
    reserved1:       u8[32], // +0x60  zero-initialized pad to 0x80
}
assert GroudonSysPage.SIZE == 128 // 2 x 64-byte cache lines

// Userspace SeqLock clock read (x86_64: lfence + rdtsc, aarch64: isb + mrs CNTVCT_EL0)
loop {
    let s1 = atomic_load_acquire(&sys.clock_seq)
    if (s1 & 1) != 0 { continue }
    if (sys.clock_flags & SYSPAGE_CLOCK_USERSPACE_SAFE) == 0 { return clock_monotonic() }
    let ns = sys.mono_base_ns + (((read_hw_counter() - sys.tsc_or_cnt_base) * sys.clock_mult) >> sys.clock_shift)
    if fence_and_load_u32(&sys.clock_seq) == s1 { return ns } // dmb ishld / barrier + seq recheck
}
```

---

## 5. `Port` Completion Semantics & Optional Mapped SPSC SQ/CQ Rings

`Port` unifies async I/O completions, readiness edges, fault/input delivery, and monotonic timers into one handle (replacing Linux's `epoll`/`io_uring`/`timerfd`/`eventfd`/`signalfd`/`wait4` split).

### 5.1 Completion & Backpressure Semantics
1. **Exactly-One Terminal Completion:** Every accepted async submission receives a kernel-assigned non-zero `req_id: u64` and emits **exactly one** terminal `PortEvent`. Any refused admission returns `(0, ERR_*)` synchronously and produces **zero** subsequent completion.
2. **Capacity Reservation on Admission (Zero-Drop Backpressure):** Upon admitting an async request, the kernel reserves one CQ slot from the `Port`'s bounded capacity. If userspace stops draining the `Port` and unreserved CQ capacity reaches `0`, new admissions fail synchronously with `ERR_AGAIN`. Completions are **never** silently dropped, overwritten, or backed by unbounded kernel queues.
3. **Coalescible Readiness vs. Non-Coalescible Completions:**
   - **Object readiness (`port_bind`):** Atomically registers interest on a handle (`ChannelEnd`, `ByteStream`, `Proc`, `Device`) **and** samples current state in the same critical section—so `Proc` exit-before-subscribe (`04-arch-hal-traps-and-scheduling.md`) or bytes-before-bind are **never** missed. Repeated readiness edges for the same binding coalesce into a single pre-reserved `PORT_EV_READY` slot.
   - **Async completions & timers:** Terminal I/O, `fs_tx_commit`, GPU/display/NIC completions, and `port_timer` expirations **never** coalesce; each delivers its exact `req_id`, `user_key`, `status`, and result payload.
4. **Cancellation (`port_cancel`):** Races legally with normal execution. Regardless of timing, the request emits **exactly one** terminal `PortEvent` carrying `OK` (completed first) or `ERR_CANCELED` (aborted in flight). **Cancellation is not rollback:** effects already committed to storage or hardware prior to cancellation remain visible.

### 5.2 Wire Structures & Optional SPSC SQ/CQ Ring Mode

```kyogre
// PortEvent.kind: 1=COMPLETE, 2=READY, 3=TIMER, 4=FAULT (04), 5=INPUT (06)
// IoSubmitEntry.opcode: 1=READ, 2=WRITE, 3=FLUSH, 4=TX_COMMIT, 5=DEV_SUBMIT, 6=PRESENT, 7=NET_TX, 8=NET_RX
struct PortEvent align 8 {
    user_key: u64,    // +0x00  caller-supplied opaque correlation key
    req_id:   u64,    // +0x08  kernel-assigned request ID (0 for readiness/input)
    kind:     u16,    // +0x10  PORT_EV_* (1..5)
    flags:    u16,    // +0x12  EV_F_COALESCED | EV_F_PEER_CLOSED
    status:   i32,    // +0x14  canonical error code (OK or ERR_*)
    result0:  u64,    // +0x18  bytes transferred / ready signal mask / timestamp
    result1:  u64,    // +0x20  secondary payload (frame seq, exit_status, aux)
    payload:  u8[24], // +0x28  inline event payload (e.g. BufferRelease / PresentationFeedback tail; 48 B InputEvents travel on bound input ring/ChannelEnd)
}
assert PortEvent.SIZE == 64 // 1 cache line

struct IoSubmitEntry align 8 {
    user_key:   u64,    // +0x00  echoed verbatim in terminal PortEvent.user_key
    target:     Handle, // +0x08  target File, Dir, or Device handle
    buf_handle: Handle, // +0x10  backing VmObj or DmaBuf handle (or HANDLE_INVALID)
    opcode:     u16,    // +0x18  IO_OP_* (1..8)
    flags:      u16,    // +0x1A  per-op flags (e.g. IO_F_FUA, IO_F_BARRIER)
    aux32:      u32,    // +0x1C  queue index / lease epoch / op modifier
    target_off: u64,    // +0x20  target byte/LBA offset (or tx_id for TX_COMMIT)
    buf_off:    u64,    // +0x28  byte offset inside buf_handle
    len:        u64,    // +0x30  transfer length in bytes
    aux64:      u64,    // +0x38  fence / present timestamp / op-specific u64
}
assert IoSubmitEntry.SIZE == 64 // 1 cache line

struct PortRingHeader align 64 {
    // Cache Line 0 (0x00..0x3F): Producer-owned index + immutable geometry
    head:       u32,    // +0x00  monotonic producer write index (release-stored)
    prod_flags: u32,    // +0x04  producer doorbell / wakeup hints
    ring_mask:  u32,    // +0x08  capacity - 1 (power of two, immutable)
    entry_size: u32,    // +0x0C  64 (IoSubmitEntry.SIZE or PortEvent.SIZE)
    magic:      u32,    // +0x10  0x50524E47 ("PRNG")
    version:    u32,    // +0x14  1
    _pad_prod:  u8[40], // +0x18  pad to isolate producer cache line
    // Cache Line 1 (0x40..0x7F): Consumer-owned index (zero false sharing)
    tail:       u32,    // +0x40  monotonic consumer read index (release-stored)
    cons_flags: u32,    // +0x44  bit 0 = RING_F_WAIT_ARMED
    _pad_cons:  u8[56], // +0x48  entries[] begins at +0x80
}
assert PortRingHeader.SIZE == 128 // 2 x 64-byte cache lines
```

- **SPSC Acquire/Release Protocol:** Each ring is strictly single-producer / single-consumer (**SQ**: user producer → kernel consumer; **CQ**: kernel producer → user consumer). Producers write `entries[head & ring_mask]` before `atomic_store_release(&head, head + 1)`; consumers `atomic_load_acquire(&head)`, read `entries[tail & ring_mask]`, and `atomic_store_release(&tail, tail + 1)`. The kernel snapshots every SQ entry into kernel-private memory before validation (TOCTOU-safe).
- **Single Active Drain Mode:** Attaching a CQ ring via `port_ring_attach` switches the `Port` exclusively to mapped-CQ draining. Calling `port_wait` with `out_events_ptr != 0` returns `ERR_BUSY` (preventing dual-consumer races); `port_wait(port, 0, 0, deadline_ns)` sleeps cleanly until `cq.head != cq.tail`, and `port_submit_batch(port, 0, 0, flags)` kicks the SQ doorbell.

---

## 6. `ChannelEnd`, `ByteStream`, and `Console` Pairing

| Primitive | Transport Shape & Bounds | Transfer, Readiness & Lifecycle Contract |
| :--- | :--- | :--- |
| **`ChannelEnd`** | Bounded framed message queue (`MAX_MSG_BYTES = 4096`, `MAX_MSG_HANDLES = 8`, depth `1..1024` within `Job` quota) | Atomic **move-on-enqueue** with per-handle rights attenuation (`RIGHT_TRANSFER`, `01`); `ERR_AGAIN` on full leaves all sender handles intact; `ERR_PEER_CLOSED` once peer drops (receiver drains queued frames first). Bulk data (`> 4 KiB`) passes a `VmObj`/`DmaBuf` handle. |
| **`ByteStream`** | Bounded nonblocking byte ring (default `64 KiB`, configurable `4 KiB..1 MiB` within `Job` quota) | Zero handle-passing overhead; obeys partial-I/O rule; independent half-close (`STREAM_SHUT_WR` / `STREAM_SHUT_RD`); `stream_read` returns `(0, OK)` on clean EOF after draining, `stream_write` returns `(0, ERR_PEER_CLOSED)` if reader closed; emits `Port` readiness edges. |

```kyogre
const CHAN_MAX_MSG_BYTES:   u32 = 4096
const CHAN_MAX_MSG_HANDLES: u32 = 8
const STREAM_SHUT_WR:       u32 = 1 << 0
const STREAM_SHUT_RD:       u32 = 1 << 1

struct ChanMsgDesc align 8 {
    bytes_ptr:   u64, // +0x00  user VA of message payload bytes
    handles_ptr: u64, // +0x08  send: HandleGrant[handles_len], recv: Handle[handles_len]
    bytes_len:   u32, // +0x10  <= CHAN_MAX_MSG_BYTES (4096)
    handles_len: u32, // +0x14  <= CHAN_MAX_MSG_HANDLES (8)
    flags:       u32, // +0x18  reserved, must be 0
    _pad:        u32, // +0x1C  reserved, must be 0
}
assert ChanMsgDesc.SIZE == 32
```

### The `Console` Pattern (Rotom & Shells — Zero Kernel PTY/Termios)
Groudon has **no** kernel PTY subsystem, `/dev/ptmx`, or `termios` line discipline. A `Console` is a pure `(ByteStream, ChannelEnd)` pairing granted at `proc_spawn`: bidirectional `ByteStream` handles carry raw UTF-8 / ANSI bytes (stdin/stdout/stderr), while one `ChannelEnd` carries typed control frames (`CON_RESIZE { cols, rows, px_w, px_h }`, `CON_CANCEL` for cooperative `Ctrl-C`, `CON_HANGUP`, `CON_FOCUS`). Line editing, VT parsing, and job control remain 100% in userspace.

**Cross-References:** `01-architecture-and-objects.md` (handles, rights, `proc_spawn`, errors) · `03-memory-and-vmm.md` (`VmSpace`/`VmObj`/`DmaBuf`, `copy_from_user`, `GroudonSysPage` map) · `04-arch-hal-traps-and-scheduling.md` (traps, `SeqLock`, futexes, `FaultRecord`) · `06-display-input-and-gpu.md` (`Device` leases, display/input, GPU submit) · `07-storage-fs-and-networking.md` (`Dir`/`File`, `fs_tx_*`, NIC queues).
