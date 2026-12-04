# 07 — Storage, Transactional Filesystem & Userspace Networking

> **Core Contract:** Groudon mediates every shared hardware queue to enforce LBA/flow isolation while transferring payloads zero-copy through registered `DmaBuf`s, ships exactly one native CoW transactional filesystem (`GFS`) with atomic multi-file commits, and keeps the entire TCP/IP stack in one restartable userspace service (`netd`) per network namespace.

---

## 1. Direct-Data, Mediated-Command Block Layer (`BlockVolume`)

A `BlockVolume` is a scoped `Device` capability (`01-architecture-and-objects.md`) bound to a single disk namespace or contiguous LBA extent `[base_lba, base_lba + lba_count)` with explicit `RIGHT_READ`, `RIGHT_WRITE`, `RIGHT_FLUSH`, `RIGHT_DMA`, and `RIGHT_WAIT` attenuation.

> **Hard Safety Rule:** **NEVER `mmap` a shared NVMe controller's real hardware Submission Queue (SQ) or doorbells into multi-tenant userspace.** An IOMMU bounds DMA memory addresses, **not** LBA ranges, NVMe namespaces, or controller-wide admin commands. Direct raw hardware assignment is permitted **exclusively** for a dedicated, isolatable controller or SR-IOV Virtual Function (VF) with independent interrupt routing and FLR reset isolation (`01-architecture-and-objects.md`, `03-memory-and-vmm.md`).

### 1.1 Mediated Zero-Copy Submission Path

Instead of exposing controller registers, userspace registers `DmaBuf` regions with the `BlockVolume` session (`buf_id`) and submits descriptors through a `Port`-backed submission/completion path (`05-syscall-abi-ports-and-ipc.md`). `BlockReq` maps 1:1 into the unified `IoSubmitEntry` envelope (`IO_OP_READ`, `IO_OP_WRITE`, `IO_OP_FLUSH`, `IO_OP_DISCARD`), using `req_id` as a caller-chosen unique outstanding request ID so `M6` batched syscalls (`port_submit_batch`) and `M7` mapped `Port` SQ/CQ rings share the identical wire contract. For every submission:

1. **Snapshot (TOCTOU Defense):** The kernel copies `BlockReq` into kernel-private memory before inspection (`01-architecture-and-objects.md`).
2. **Per-Opcode Validation:** Unknown `op` values or unrecognized `flags` bits return `ERR_INVAL`; missing capability rights return `ERR_ACCESS`. Each opcode enforces exact, overflow-safe rules:
   - **`BLOCK_OP_READ` / `BLOCK_OP_WRITE`:** Requires `RIGHT_READ` (`READ`) or `RIGHT_WRITE` (`WRITE`); `block_count > 0` (`ERR_INVAL`); overflow-safe volume bounds `lba <= volume.lba_count && block_count <= volume.lba_count - lba` (`ERR_RANGE`); checked byte length `bytes = checked_mul_u64(block_count, sector_size)` with no `u64` overflow (`ERR_RANGE`); valid registered `buf_id != 0` (`ERR_INVAL`) with sector-aligned `buf_offset` (`buf_offset % sector_size == 0`, `ERR_INVAL`) and overflow-safe buffer bounds `buf_offset <= buf.len && bytes <= buf.len - buf_offset` (`ERR_RANGE`); and compatible `DmaBuf` direction (`DMA_FROM_DEVICE` or `DMA_BIDIR` for `READ`; `DMA_TO_DEVICE` or `DMA_BIDIR` for `WRITE`; `ERR_ACCESS` otherwise). `BLOCK_F_FUA` is permitted only on `BLOCK_OP_WRITE` (`ERR_INVAL` otherwise).
   - **`BLOCK_OP_FLUSH`:** Requires `RIGHT_FLUSH`; must set `lba == 0`, `block_count == 0`, `buf_id == 0`, `buf_offset == 0`, and `flags == 0` (`ERR_INVAL` otherwise).
   - **`BLOCK_OP_DISCARD`:** Requires `RIGHT_WRITE`; `block_count > 0` (`ERR_INVAL`), overflow-safe volume bounds `lba <= volume.lba_count && block_count <= volume.lba_count - lba` (`ERR_RANGE`), and `buf_id == 0`, `buf_offset == 0`, `flags == 0` (`ERR_INVAL` otherwise).
3. **Zero-Copy Translate:** Translates `lba + volume.base_lba` and registered `DmaBuf` IOVAs directly into NVMe PRP/SGL entries or VirtIO-Blk descriptors—aligned payload bytes move directly between media and `DmaBuf` frames with zero kernel copy.
4. **Complete:** On IRQ/poll completion, the kernel posts `BlockCq` (mapped into `PortEvent`) to the bound `Port`. Unquiesceable hardware failures quarantine pinned frames and return `ERR_DEVICE_LOST` (`03-memory-and-vmm.md`).

```kyogre
// BlockReq.op values (map 1:1 to IoSubmitEntry IO_OP_READ/WRITE/FLUSH/DISCARD)
const BLOCK_OP_READ:    u16 = 1 // requires RIGHT_READ
const BLOCK_OP_WRITE:   u16 = 2 // requires RIGHT_WRITE
const BLOCK_OP_FLUSH:   u16 = 3 // requires RIGHT_FLUSH (drains prior writes to media)
const BLOCK_OP_DISCARD: u16 = 4 // requires RIGHT_WRITE (best-effort TRIM/Deallocate)

// BlockReq.flags bits
const BLOCK_F_FUA:      u16 = 1 << 0 // Force Unit Access: bypass volatile drive write cache

// BlockCq.flags bits
const BLOCK_CQ_MEDIA:   u32 = 1 << 0 // durable on non-volatile media (FLUSH or FUA write)

struct BlockReq align 8 {
    req_id:      u64, // +0x00  caller-chosen unique outstanding request ID echoed in BlockCq
    lba:         u64, // +0x08  volume-relative starting logical block address (0 for FLUSH)
    buf_id:      u64, // +0x10  registered DmaBuf ID (0 for BLOCK_OP_FLUSH / DISCARD)
    buf_offset:  u64, // +0x18  byte offset into registered DmaBuf (sector-aligned; 0 for FLUSH / DISCARD)
    block_count: u32, // +0x20  number of logical blocks (0 for BLOCK_OP_FLUSH)
    op:          u16, // +0x24  BLOCK_OP_* (1=READ, 2=WRITE, 3=FLUSH, 4=DISCARD)
    flags:       u16, // +0x26  BLOCK_F_* (b0=FUA on WRITE only; unknown bits -> ERR_INVAL)
    user_data:   u64, // +0x28  opaque caller cookie echoed unchanged in BlockCq
}
assert BlockReq.SIZE == 48

struct BlockCq align 8 {
    req_id:      u64, // +0x00  matching BlockReq.req_id
    user_data:   u64, // +0x08  matching BlockReq.user_data
    blocks_done: u32, // +0x10  logical blocks actually transferred
    status:      i32, // +0x14  OK (0) or canonical negative error (ERR_IO, ERR_RANGE, ...)
    flags:       u32, // +0x18  BLOCK_CQ_* completion attributes
    _pad:        u32, // +0x1C  reserved, must be 0
}
assert BlockCq.SIZE == 32
```

### 1.2 Backend Matrix & Ordering / Durability Contracts

| Mode / Backend | Hardware Exposure | Isolation & Recovery Mechanism |
| :--- | :--- | :--- |
| **VirtIO-Blk (Mediated)** | Kernel owns virtqueues; userspace sees `BlockVolume` (`Device`) | Kernel validates LBA/rights on snapshot `BlockReq`; zero-copy `DmaBuf` scatter-gather; VirtIO device reset on hang (`09-bringup-milestones-and-verification.md`). |
| **NVMe (Mediated, Default)** | Kernel owns Admin + I/O SQ/CQ & doorbells; userspace sees `BlockVolume` | Kernel validates namespace + LBA extent, builds PRP/SGL from registered `DmaBuf` IOVAs; shared controller safe across untrusted `Job`s. |
| **Dedicated NVMe / SR-IOV VF** | Exclusive raw controller or SR-IOV VF lease (`RIGHT_CONTROL \| RIGHT_DMA`) | Hardware IOMMU domain + independent MSI-X + PCIe FLR isolation; unquiesceable reset failure quarantines pinned frames (`03-memory-and-vmm.md`). |

| Rule | Contract & Error Behavior |
| :--- | :--- |
| **Ordinary `WRITE`** | Completion (`OK`) guarantees DMA read from `DmaBuf` finished, **not** non-volatile persistence (data may reside in volatile controller cache). |
| **`BLOCK_F_FUA`** | Forces media persistence for that single write before completing; sets `BLOCK_CQ_MEDIA`. |
| **`BLOCK_OP_FLUSH`** | Drains all previously **completed** writes on the same `BlockVolume` to non-volatile media before completing with `BLOCK_CQ_MEDIA`. |
| **Cross-Queue Ordering** | **Never implicit.** Independent queues or concurrent in-flight requests may reorder freely; callers must wait for completion before issuing dependent writes or `FLUSH`. |
| **Raw vs Mounted Exclusion** | A writable backing extent may **never** be exposed as both a raw `BlockVolume` and a mounted filesystem simultaneously; conflicting open/mount returns `ERR_BUSY`. |

---

## 2. Native Copy-on-Write Transactional Filesystem (`GFS`)

Groudon rejects a 50-filesystem Linux VFS maze (`10-simplicity-and-complexity-budget.md`). The in-kernel filesystem layer is frozen at three minimal implementations:

| Filesystem | Backing | Role in Groudon v1 |
| :--- | :--- | :--- |
| **`GFS`** | `BlockVolume` | Single native read/write Copy-on-Write (CoW) extent filesystem with atomic multi-file transactions |
| **`tmpfs`** | `VmObj` (RAM) | Volatile scratch storage; every byte billed deterministically to owning `Job` (`03-memory-and-vmm.md`) |
| **`initrd.lz4`** | Boot RAM | Read-only `/sys` asset tree (system binaries, `netd`, `/sys/fonts`, shaders; `02-boot-and-platform.md`) |

*FAT32 note:* The UEFI PE32+ loader reads the ESP before `ExitBootServices()` (`02-boot-and-platform.md`). A minimal read-only FAT32 driver is added **only** if a concrete installer/update tool requires post-boot ESP inspection.

### 2.1 Capability-Rooted `Dir` Confined Resolution

- **Subtree Confinement:** Every `Dir` handle anchors a strict subtree root—there is no ambient `/` namespace (`01-architecture-and-objects.md`). Path walks reject leading `/` (absolute paths), any `..` traversal escaping above the anchor `Dir`, absolute symlink targets (v1 omits symlinks entirely), unauthorized mount crossings, and missing rights with `ERR_ACCESS`.
- **Inode-Pinned Handles & Concurrent Renames:** Path resolution runs against consistent metadata generation snapshots using lock-free validation-and-retry. Once opened, a `File` or `Dir` handle identifies its immutable inode/object ID, never a pathname, so concurrent renames never detach or redirect live handles.

### 2.2 First-Class Multi-File Transactions (`fs_tx_begin` / `fs_tx_stage` / `fs_tx_commit`)

Native multi-file transactions directly eliminate Regigigas's fragile 4-step `fsync` + `renameat2` + `flock` persistence dance (`01-architecture-and-objects.md`):

1. **`fs_tx_begin(dir, flags) -> (tx_id, err)`:** Opens a transaction token (`tx_id: u64`, scoped to the owning `Proc` and `GFS` volume—not a 13th public object type) anchored at the volume's current committed `generation`.
2. **`fs_tx_stage(dir, tx_id, op_desc_ptr)`:** Records file creations, staged data writes, unlinks, and intra-volume atomic renames into private CoW staging extents and metadata deltas without mutating live visible trees.
3. **`fs_tx_commit(dir, tx_id, port, user_key, flags) -> (req_id, err)`:** Submits an async durability commit executing a strict 4-step serialized barrier—**explicitly awaiting hardware completion of EVERY step before issuing the next**—and posting a terminal `PortEvent` (`05-syscall-abi-ports-and-ipc.md`):
   1. **Freeze & Write CoW Payload:** Freeze `tx_id` against further `fs_tx_stage` mutations; write all new data extents and CoW B-tree metadata nodes to unallocated blocks and **await completion of every write** (abort with `ERR_IO` / `ERR_DEVICE_LOST` on any error before touching any superblock).
   2. **Pre-Superblock Media Barrier:** Issue `BLOCK_OP_FLUSH` on the backing `BlockVolume` and **await `BLOCK_CQ_MEDIA` completion** before touching any superblock so every referenced block is durable on non-volatile media before any root pointer moves.
   3. **Alternating 4 KiB Superblock Write:** Write the alternating dual-slot `GfsSuperblock` (with incremented `generation` and freshly computed `crc32c`) to its dedicated **4 KiB-aligned filesystem block** (`block_idx = (generation + 1) & 1`, i.e., **Block 0 at byte `0` or Block 1 at byte `4096`** — two non-overlapping 4 KiB physical failure units so 512e drives never share a physical sector between superblock slots) and **await write completion**.
   4. **Post-Superblock Media Barrier:** Issue a second `BLOCK_OP_FLUSH`, **await `BLOCK_CQ_MEDIA` completion**, and only then advance the volume's committed `generation` and post `OK` to `port`.

**Concurrency, Recovery & Failure Invariants:**
- **Serialized Commits + Whole-Volume Generation Check (v1):** v1 serializes `fs_tx_commit` per volume and **rejects ANY transaction whose base `generation` != current volume `generation` with `ERR_CONFLICT`**—keeping v1 commit dead-simple and eliminating unverified tree-merging or rebasing. Callers retry deterministically from a fresh `fs_tx_begin`.
- **Retained Previous Generation & Live Views:** Blocks reachable from the previous committed superblock **must not** be reclaimed or overwritten by the allocator until the new checkpoint's post-superblock `FLUSH` completes (and blocks referenced by active `VMO_KIND_FILE_RO` views stay pinned until those views drop; see `§2.3`). On power loss, mount selects the highest-`generation` superblock slot (`Block 0` or `Block 1`) with a valid `crc32c`.
- **No Cross-Volume Atomic Rename:** Renames across distinct `GFS` volumes return `ERR_UNSUPPORTED`.
- **Lost Completion != Rollback:** If the caller crashes or the device disconnects mid-commit (`ERR_DEVICE_LOST` / `ERR_IO`), the transaction's outcome is **unknown** (never assumed rolled back); recovery inspects committed state on restart.

| Operation | Required Rights | Semantics & Canonical Errors |
| :--- | :--- | :--- |
| `fs_tx_begin(dir, flags)` | `RIGHT_WRITE` on `Dir` | Snapshots volume `generation`, returns `(tx_id, OK)` or `ERR_QUOTA` / `ERR_UNSUPPORTED` (non-`GFS`). |
| `fs_tx_stage(dir, tx_id, op_desc_ptr)` | `RIGHT_WRITE` on target `Dir`/`File` | Stages `WRITE_EXTENT`, `CREATE`, `UNLINK`, or intra-volume `RENAME`; validates confinement (`ERR_ACCESS`, `ERR_NOT_FOUND`, `ERR_EXISTS`, `ERR_UNSUPPORTED`). |
| `fs_tx_commit(dir, tx_id, port, user_key, flags)` | `RIGHT_FLUSH` on anchor `Dir` | Async serialized 4-step barrier (await CoW writes → await `FLUSH` → await 4 KiB superblock write → await `FLUSH`); rejects stale base `generation` (`PortEvent`: `OK`, `ERR_CONFLICT`, `ERR_IO`, `ERR_DEVICE_LOST`). |
| `fs_tx_abort(dir, tx_id)` | Owning `Proc` (auto on exit) | Discards all private staging extents and metadata deltas with zero media mutation (`OK`). |

```kyogre
const GFS_SUPER_MAGIC: u64 = 0x47524F5544465331 // "GROUDFS1"
const GFS_VERSION_1:   u32 = 1

// GfsSuperblock.flags bits
const GFS_F_RDONLY:    u32 = 1 << 0 // read-only volume seal
const GFS_F_CLEAN:     u32 = 1 << 1 // cleanly unmounted checkpoint

struct GfsSuperblock align 8 {
    magic:          u64,    // +0x00  GFS_SUPER_MAGIC ("GROUDFS1")
    version:        u32,    // +0x08  GFS_VERSION_1 (1)
    block_size:     u32,    // +0x0C  extent block size in bytes (4096 in v1)
    generation:     u64,    // +0x10  monotonic checkpoint generation (4 KiB block_idx = generation & 1)
    root_tree_lba:  u64,    // +0x18  block LBA of CoW inode/dir/extent root B-tree
    alloc_tree_lba: u64,    // +0x20  block LBA of CoW free-extent allocator B-tree
    total_blocks:   u64,    // +0x28  total volume capacity in block_size units
    free_blocks:    u64,    // +0x30  unallocated blocks at this committed generation
    volume_uuid:    u8[16], // +0x38  RFC 4122 volume identifier
    flags:          u32,    // +0x48  GFS_F_* volume flags
    crc32c:         u32,    // +0x4C  Castagnoli CRC32C over [0x00..0x80) with crc32c == 0
    _pad:           u8[48], // +0x50  zero-filled reserved pad to 2 cache lines
}
assert GfsSuperblock.SIZE == 128
```

### 2.3 Page Cache, `VmObj` Backing & Deferred Features

- **Immutable Read Mappings, Pinned Extents & Zero-Copy I/O:** Read-only `File` mappings share immutable page-cache `VmObj`s (`VMO_KIND_FILE_RO`, created via `file_as_vmo`, `03-memory-and-vmm.md`); whole-page aligned reads/writes bypass double buffering. Extents referenced by any active immutable file-backed `VmObj` remain pinned in a live-view reference set and **must not** be reclaimed by the `GFS` allocator until the final `VmObj` view drops, even across subsequent checkpoints. Transactional writes populate private staging objects frozen at `fs_tx_commit`—Groudon **never** promises atomic durability for arbitrary mutations through live shared mappings.
- **Userspace Storage Engines:** `std/storage/wal` and `std/storage/kkv` remain userspace libraries consuming `BlockVolume` + `GFS` durable primitives rather than bloating kernel space.
- **Explicitly Deferred in v1 (`10-simplicity-and-complexity-budget.md`):** User-visible snapshots, reflinks, transparent FS compression, deduplication, and symlinks.

---

## 3. Userspace Networking — `NetQueue` Rings + Restartable `netd`

> **Decisive Architecture Call:** Ethernet, ARP/ND, IPv4/IPv6, ICMP, routing, UDP, TCP, firewall, and NAT execute in **one trusted, restartable userspace network service (`netd`) per network namespace**. Groudon maintains **zero duplicate in-kernel TCP/IP stack** (`10-simplicity-and-complexity-budget.md`).

### 3.1 Kernel vs `netd` Responsibility Split

| Layer | Owner | Exact Scope & Primitives |
| :--- | :--- | :--- |
| **NIC Hardware & `NetQueue`** | **Kernel** | PCIe/MMIO NIC init (**VirtIO-Net** first, then **Intel I210 / e1000e / ixgbe**), HW RX/TX descriptor rings, registered `DmaBuf` packet pools, IRQ moderation, per-queue work budgets (RX floods cannot starve kernel execution or `Job`-fair scheduling per `04-arch-hal-traps-and-scheduling.md`), exposing `NetQueue` `Device` capabilities (`RIGHT_READ`, `RIGHT_WRITE`, `RIGHT_DMA`, `RIGHT_WAIT`). |
| **L2–L4 Protocol Service** | **`netd` (Userspace)** | Ethernet/VLAN, ARP/ND, IPv4/IPv6, ICMP, routing, NAT, firewall, UDP, TCP state machine, port ownership table, RSS worker sharding. Launched from `initrd.lz4` into an isolated `Job`. |
| **Application Transport API** | **Apps via `ChannelEnd` + `ByteStream`** | `netd` serves `listen`, `accept`, `connect`, and datagram endpoints over `ChannelEnd` (`05-syscall-abi-ports-and-ipc.md`), returning waitable `ByteStream` handles for TCP streams. **Regigigas** runs Kyogre `std/net/{http,ws,tls13}` in-process over `netd`'s `ByteStream` with **zero NIC privilege**. |

```kyogre
// NetPktDesc.flags bits
const NET_PKT_CSUM_VALID: u32 = 1 << 0 // RX: HW verified L3/L4 checksum; TX: offload csum
const NET_PKT_RX_OK:      u32 = 1 << 1 // RX: frame passed MAC/CRC checks (no HW error)
const NET_PKT_GSO_TCPV4:  u32 = 1 << 2 // TX: TCPv4 segmentation offload requested
const NET_PKT_GSO_TCPV6:  u32 = 1 << 3 // TX: TCPv6 segmentation offload requested
const NET_PKT_VLAN_VALID: u32 = 1 << 4 // vlan_tci carries valid 802.1Q tag

struct NetPktDesc align 8 {
    buf_id:    u64, // +0x00  registered DmaBuf packet-pool ID
    offset:    u32, // +0x08  byte offset of L2 frame start within pool DmaBuf
    len:       u32, // +0x0C  frame payload length in bytes
    flags:     u32, // +0x10  NET_PKT_* checksum / GSO / RX-status / VLAN flags
    queue_id:  u16, // +0x14  hardware RX/TX queue index (RSS flow queue)
    vlan_tci:  u16, // +0x16  802.1Q VLAN TCI when NET_PKT_VLAN_VALID is set
    user_data: u64, // +0x18  opaque netd slot/mbuf cookie echoed on completion
}
assert NetPktDesc.SIZE == 32
```

### 3.2 App-Facing `netd` Contract & Operational Rules

Applications never touch `NetQueue` handles; they speak framed RPC requests over a `ChannelEnd` granted to `netd` (`05-syscall-abi-ports-and-ipc.md`):

| `netd` Control Verb | Transferred Handle(s) | Contract & Failure Behavior |
| :--- | :--- | :--- |
| `listen(proto, addr, port, flags)` | Returns listener `ChannelEnd` | Claims port ownership (or opt-in reuse group) centrally in `netd`; returns `ERR_BUSY` / `ERR_ACCESS` on conflict. |
| `accept(listener)` | Delivers TCP `ByteStream` + peer meta | Waitable via `Port`; zero NIC privilege in caller; `ERR_PEER_CLOSED` on listener teardown or `netd` restart. |
| `connect(addr, port)` | Returns connected TCP `ByteStream` | Non-blocking or deadline-bounded (`ERR_TIMED_OUT`, `ERR_PEER_CLOSED`, `ERR_DEVICE_LOST`). |
| `dgram_bind(addr, port)` | Returns framed `ChannelEnd` | Bounded per-datagram messages with explicit source/destination tuple; drops or returns `ERR_AGAIN` under backpressure. |

1. **Centralized Port Ownership:** `netd` is the sole authority over TCP/UDP port bindings within its network namespace, enforcing explicit capability delegation or opt-in reuse groups (`ERR_BUSY` / `ERR_ACCESS` on conflict)—eliminating per-process private TCP stack wars.
2. **Strict Zero-Copy Isolation Boundary:**
   - **NIC ↔ `netd`:** Zero-copy via registered `DmaBuf` packet pools (`NetPktDesc` rings + `Port` notifications).
   - **`netd` ↔ Applications:** `netd` ↔ app transfers over `stream_write` + `stream_read` use **kernel-buffered `ByteStream` rings** (copy into the `ByteStream` ring on write + copy out on read)—ensuring zero shared DMA pages between flows to protect tenant isolation and because **TX DMA completion != TCP retransmission retirement** (`netd` must retain segments until peer ACK). Single-copy mapped stream rings remain a measured post-v1 optimization.
3. **Raw L2 / Bypass Fast Path:** Direct userspace L2 ring access requires either a dedicated NIC / SR-IOV VF assignment (with IOMMU + FLR isolation) or a `netd`-enforced hardware steering and MAC/IP anti-spoofing filter.
4. **Honest Restart & Many-Core Scaling:** `netd` boots directly from `initrd.lz4`. If `netd` crashes or restarts, `netd` teardown invokes `STREAM_ABORT` (`05-syscall-abi-ports-and-ipc.md`) on all app `ByteStream` endpoints (and closes all `ChannelEnd` peers) so applications deterministically observe `ERR_PEER_CLOSED` / `ERR_DEVICE_LOST`—explicitly distinct from a clean TCP `FIN` (`STREAM_SHUT_WR`) EOF—and Groudon never fakes seamless TCP survival across service death. On many-core hosts, `netd` scales horizontally by sharding worker threads across per-queue `NetQueue` handles by RSS flow hash before ever considering moving TCP into the kernel.

### 3.3 Staged Transport Bring-Up Roadmap (`09-bringup-milestones-and-verification.md`)

| Stage | Target Hardware / Env | Locked Deliverable & Verification Gate |
| :--- | :--- | :--- |
| **Stage 1 (`M6` Bring-Up)** | QEMU VirtIO-Net + 2-guest TAP | Static IPv4, ARP, ICMP, UDP, and TCP `listen`/`accept`/`connect` over `ByteStream`; 2-guest QEMU TAP throughput & `netd` crash-restart recovery test. |
| **Stage 2 (`M7`–`M8` Hardening)** | VirtIO-Net + Intel I210 / e1000e / ixgbe | DHCPv4, IPv6/ND, congestion control, PMTU discovery, RSS worker sharding, and adversarial malformed-packet fuzzing against `netd` with bounded memory (`Job` quota). |
