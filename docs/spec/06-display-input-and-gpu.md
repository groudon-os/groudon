# 06 — Display Scanout, Input Events & Zero-Libc GPU

> **Core Contract:** One 32-byte `Surface` and 48-byte `InputEvent` ABI serves bare-metal direct scanout and composited desktops identically with honest presentation telemetry, deterministic buffer release, and a security-gated zero-libc GPU submission boundary.

---

## 1. Display Architecture — One Producer ABI, Two Destinations

Groudon splits display ownership into two orthogonal capabilities built strictly on the 12 public object types (`01-architecture-and-objects.md`):

- **`DisplayLease`** (scoped display `Device` handle requiring `RIGHT_MODESET`): grants revocable ownership of physical connectors, CRTCs, planes, and scanout modes. Mode changes use an explicit two-phase atomic contract: `modeset_test` validates timings, formats, and plane constraints without touching hardware, and `modeset_commit` applies atomically or leaves active scanout untouched on error (`ERR_INVAL` / `ERR_UNSUPPORTED` / `ERR_BUSY`). A privileged recovery supervisor holding `RIGHT_CONTROL` on the display `Device` can revoke a wedged `DisplayLease` at any time — advancing the lease epoch (failing stale operations with `ERR_DEVICE_LOST`), quiescing scanout DMA (`03-memory-and-vmm.md`), and blanking or restoring a known-good fallback console mode.
- **`PresentEndpoint`** (producer ABI): either a direct-scanout `Device` endpoint or a userspace-compositor `ChannelEnd` + `Port` endpoint speaking the **exact same** `Surface`, `PresentReq`, `PresentationFeedback`, `BufferRelease`, and `InputEvent` wire structs. Fullscreen bare-metal apps (Rotom, Regigigas) may hold both a `DisplayLease` and direct `PresentEndpoint`; on a desktop, the compositor holds the `DisplayLease` and issues `PresentEndpoint`s to clients with zero Wayland/X11 pixel protocol tax (any window control channel handles only placement, focus, and resize).

### 1.1 Wire Structures & Backing Import Contract

`Surface.backing_id` is an endpoint-scoped numeric ID installed via an authorized `present_import_backing(endpoint, backing_handle, modifier_desc)` call accepting a `VmObj` (`RIGHT_READ`) or `DmaBuf` (`RIGHT_READ | RIGHT_DMA`). Non-linear/tiled format modifiers (e.g., linear, DCC, AFBC) are negotiated strictly on backing import and **never** encoded inside `stride_bytes`.

```kyogre
// Surface.format values
const FMT_ARGB8888_PREMUL: u16 = 1 // sRGB, 0xAARRGGBB word (B,G,R,A LE), R,G,B <= A
const FMT_XRGB8888:        u16 = 2 // sRGB, opaque (alpha byte ignored)
const FMT_RGBA16F:         u16 = 3 // linear IEEE-754 half-float (HDR / GPU compute)

// PresentReq.flags bits
const PRESENT_FIFO:           u32 = 0      // ordered queue (default max 3 outstanding)
const PRESENT_MAILBOX:        u32 = 1 << 0 // replace pending unlatched frame immediately
const PRESENT_REQUIRE_DIRECT: u32 = 1 << 1 // reject copy/composite fallback (ERR_UNSUPPORTED)

// PresentationFeedback.status & flags
const PF_STATUS_LATCHED:      u32 = 1
const PF_STATUS_DROPPED:      u32 = 2
const PF_STATUS_FAILED:       u32 = 3
const PF_TIME_VALID:          u32 = 1 << 0 // latch_time_ns is genuine hardware timestamp
const PF_SEQ_VALID:           u32 = 1 << 1 // refresh_seq is genuine hardware vblank count
const PF_DIRECT_SCANOUT:      u32 = 1 << 2 // scanned out directly without copy/composite

struct Surface {
    backing_id:   u64, // +0x00 endpoint-scoped ID for imported VmObj/DmaBuf
    byte_offset:  u64, // +0x08 byte offset inside backing
    width:        u32, // +0x10 width in pixels
    height:       u32, // +0x14 height in pixels
    stride_bytes: u32, // +0x18 row stride in bytes
    format:       u16, // +0x1C 1=ARGB8888_PREMUL (0xAARRGGBB / B G R A LE), 2=XRGB8888, 3=RGBA16F
    flags:        u16, // +0x1E layout/alpha flags
}
assert Surface.SIZE == 32

struct PresentReq {
    surface:        Surface, // +0x00 32-byte Surface descriptor
    present_id:     u64,     // +0x20 caller-chosen monotonic present cookie
    damage_ptr:     u64,     // +0x28 optional VA of RectU32[damage_count] hints (0 = full)
    damage_count:   u32,     // +0x30 count of damage hint rects (max 16)
    flags:          u32,     // +0x34 PRESENT_* flags
    target_time_ns: u64,     // +0x38 earliest desired latch time in monotonic ns (0 = ASAP)
}
assert PresentReq.SIZE == 64

struct PresentationFeedback {
    present_id:    u64, // +0x00 matches PresentReq.present_id
    latch_time_ns: u64, // +0x08 monotonic latch timestamp (0 unless PF_TIME_VALID)
    refresh_seq:   u64, // +0x10 hardware vblank sequence (0 unless PF_SEQ_VALID)
    status:        u32, // +0x18 PF_STATUS_*
    flags:         u32, // +0x1C PF_* validity & scanout flags
}
assert PresentationFeedback.SIZE == 32

struct BufferRelease {
    present_id:    u64, // +0x00 present_id whose backing is now safe to overwrite
    backing_id:    u64, // +0x08 released endpoint-scoped backing_id
    release_flags: u32, // +0x10 bit 0 = cache sync required, bit 1 = endpoint lost
    _pad:          u32, // +0x14 reserved, must be 0
}
assert BufferRelease.SIZE == 24
```

- **Pixel & Plane Invariants:** `FMT_ARGB8888_PREMUL` is sRGB-encoded with premultiplied alpha (`R, G, B <= A`). On an opaque primary scanout plane, `FMT_XRGB8888` ignores the top byte and `FMT_ARGB8888_PREMUL` displays as composited over opaque black (`0xFF000000`) when hardware supports alpha-ignore, else returns `ERR_UNSUPPORTED`.
- **Queueing & Damage Hints:** Default FIFO mode bounds outstanding presents per endpoint (default `3` for double/triple buffering, returning `ERR_AGAIN` when full). `PRESENT_MAILBOX` replaces the latest unlatched queued frame and immediately emits `PF_STATUS_DROPPED` + `BufferRelease` for the superseded frame. Damage rects (`RectU32 { x, y, w, h }`) are **optimization hints only**, never synchronization barriers: the backing must always contain a complete valid frame.
- **Split Notifications & Buffer-Release Invariant:** Every `PresentReq` produces two distinct `Port` events (`05-syscall-abi-ports-and-ipc.md`):
  1. **`PresentationFeedback`** reports whether the frame was `LATCHED`, `DROPPED`, or `FAILED`. Backends populate `latch_time_ns` and `refresh_seq` **only when genuinely known** — fabricating vblank timestamps on GOP or VirtIO is strictly forbidden.
  2. **`BufferRelease`** signals that downstream has finished reading the backing. **Critical invariant:** if scanout is displaying buffer `A`, latching **`B`** releases **`A`** — never `B`. A compositor sampling `A` releases `A` when sampling finishes; promoting `A` to direct scanout retains `A` until scanout retires it upon latching a subsequent buffer.

### 1.2 Honest Backend Contract Matrix

| Backend | Scanout / Transfer Path | `PresentationFeedback` Honesty | `BufferRelease` Timing | `PRESENT_REQUIRE_DIRECT` |
| :--- | :--- | :--- | :--- | :--- |
| **UEFI GOP** (`02-boot-and-platform.md`) | CPU copy of damage rects into linear WC framebuffer | Copy completion only (`PF_TIME_VALID=0`, `PF_SEQ_VALID=0`; zero fake vblank) | Immediately after FB copy finishes | `ERR_UNSUPPORTED` |
| **VirtIO-GPU 2D** | `TRANSFER_TO_HOST_2D` + `RESOURCE_FLUSH` over virtqueue | Device command completion (`!=` monitor latch; `PF_SEQ_VALID=0`) | Upon virtqueue completion IRQ | `ERR_UNSUPPORTED` |
| **Native Display Engine** | Direct `DmaBuf` import, modifier/stride validation, hardware vblank flip | Genuine hardware vblank IRQ timestamp & counter (`PF_TIME_VALID \| PF_SEQ_VALID \| PF_DIRECT_SCANOUT`) | Latching `B` releases prior scanout buffer `A` | Allowed; incompatible stride/modifier -> `ERR_UNSUPPORTED` |
| **Userspace Compositor** | Samples client `Surface` into leased output, or promotes fullscreen client to direct scanout | Mirrors compositor commit or promoted hardware vblank (`PF_DIRECT_SCANOUT` iff promoted) | Sampling done -> release `A`; promoted -> release `A` when scanout retires `A` | Forwarded to direct-scanout check or `ERR_UNSUPPORTED` |

---

## 2. Canonical Input Events & Immutable System Assets

The kernel normalizes USB HID (xHCI), VirtIO-Input, and optional legacy PS/2 into one 48-byte `InputEvent` stream delivered over a bound input `ChannelEnd` or shared input ring whose readiness signals `Port` (direct seat), or forwarded verbatim by a desktop compositor.

```kyogre
// InputEvent.kind values
const IN_KEY:            u16 = 1 // physical HID key + optional UTF-32 translation
const IN_TEXT:           u16 = 2 // committed IME/compose UTF-32 (mutually distinct from IN_KEY)
const IN_POINTER_MOVE:   u16 = 3 // pointer motion (coalesceable)
const IN_POINTER_BTN:    u16 = 4 // pointer button press/release
const IN_WHEEL:          u16 = 5 // scroll wheel (1/120 detent precision)
const IN_RESIZE:         u16 = 6 // endpoint surface geometry / scale change
const IN_FOCUS:          u16 = 7 // keyboard/pointer focus gained or lost
const IN_OVERFLOW_RESET: u16 = 8 // queue overflow notice + state resync snapshot

// InputEvent.mods bitmask (post-transition modifier state)
const MOD_SHIFT: u32 = 1 << 0
const MOD_CAPS:  u32 = 1 << 1
const MOD_CTRL:  u32 = 1 << 2
const MOD_ALT:   u32 = 1 << 3
const MOD_SUPER: u32 = 1 << 4

// InputEvent.flags for IN_KEY
const KEY_DOWN:   u16 = 1 << 0
const KEY_UP:     u16 = 1 << 1
const KEY_REPEAT: u16 = 1 << 2

struct InputEvent {
    time_ns: u64, // +0x00 monotonic kernel capture timestamp
    seq:     u64, // +0x08 strictly monotonic per-route sequence number
    device:  u32, // +0x10 stable logical input device ID (0 = synthetic/seat)
    mods:    u32, // +0x14 post-transition MOD_* bitmask
    kind:    u16, // +0x18 IN_* event kind
    flags:   u16, // +0x1A kind-specific flags (KEY_*, BTN_*, ABS/REL, FOCUS_*)
    code:    u32, // +0x1C KEY: (hid_page << 16) | hid_usage / BTN: id / TEXT: count
    a:       i32, // +0x20 KEY: UTF-32 or 0 / TEXT: scalar0 / MOVE: dx / WHEEL: dx_120 / RESIZE: w
    b:       i32, // +0x24 TEXT: scalar1 / MOVE: dy / WHEEL: dy_120 / RESIZE: h
    c:       i32, // +0x28 TEXT: scalar2 / MOVE: abs_x / RESIZE: scale_milli
    d:       i32, // +0x2C TEXT: scalar3 / MOVE: abs_y / OVERFLOW: dropped_count
}
assert InputEvent.SIZE == 48
```

| `kind` | Payload Semantics & Invariants |
| :--- | :--- |
| `IN_KEY` | `code` carries canonical USB HID `(page << 16) \| usage` so physical shortcuts (`Ctrl+C`) stay invariant across QWERTY/AZERTY/Dvorak. `a` holds translated UTF-32 scalar (or `0` for non-printing/IME-consumed keys). `mods` reflects post-transition state; `flags` marks `KEY_DOWN \| KEY_UP \| KEY_REPEAT`. |
| `IN_TEXT` | Committed IME or dead-key compose output (`code` = scalar count `1..4` packed in `a..d`). **Mutually distinct from `IN_KEY`:** whenever text commits via `IN_TEXT`, the originating `IN_KEY` sets `a = 0` so apps never double-insert text. |
| `IN_POINTER_MOVE` / `BTN` / `WHEEL` | `MOVE` provides relative `(a=dx, b=dy)` and optional absolute `(c=abs_x, d=abs_y)`. `BTN` reports `code` + `DOWN/UP` + `(a=x, b=y)`. `WHEEL` uses 1/120th detent ticks `(a=dx_120, b=dy_120)` for smooth scrolling. |
| `IN_RESIZE` / `IN_FOCUS` | `RESIZE` delivers `(a=width_px, b=height_px, c=scale_milli)`. `FOCUS` notifies gain/loss so clients clear local transient chords cleanly. |
| `IN_OVERFLOW_RESET` | Emitted when non-coalesceable events overflow: carries exact `seq` gap (`d = dropped_count`), `code = depressed_buttons_mask`, followed immediately by a state snapshot of currently held keys/buttons. |

- **Single Repeat Owner:** Exactly **one** repeat owner exists per input route. For direct-scanout seats (bare-metal Rotom), the kernel boot console owns keymap translation and key repeat. On a desktop, the authorized seat owner (compositor/input daemon) takes exclusive layout, compose/IME, and repeat ownership while suppressing kernel repeat.
- **Zero Lost Key-Ups & Secure Attention:** Pending `IN_POINTER_MOVE` packets coalesce in-place before any drop can occur. On queue saturation, the kernel emits `IN_OVERFLOW_RESET` with the full depressed-state snapshot — **never silently losing a key-up**. A kernel-reserved **Secure Attention Key (SAK)** chord is intercepted before seat routing to trigger trusted recovery and `DisplayLease` revocation even if userspace hangs.
- **Immutable System Assets & Typed `sysinfo`:** Boot mounts read-only `Dir` trees at `/sys/fonts` (shipping a guaranteed monospace `.ttf`, e.g., `/sys/fonts/mono.ttf`, so Rotom opens it in one call with zero `fc-match` or directory crawls) and `/sys/keymaps` (compact binary tables). System/display metadata is exposed via capability-gated typed `sysinfo` queries (`05-syscall-abi-ports-and-ipc.md`) rather than exposing raw ACPI/SMBIOS tables or hardware identifiers to unprivileged processes.

---

## 3. Zero-Libc GPU Compute & Graphics (`shader_ir` Aligned)

GPU acceleration keeps shader compilation and packet encoding in Kyogre userspace while retaining hardware isolation, memory pinning, and fault recovery in-kernel.

| Layer | Owns | Explicitly Does NOT Own |
| :--- | :--- | :--- |
| **Groudon Kernel** | PCIe/MMIO & firmware bring-up, GPUVM/IOMMU page tables (`03-memory-and-vmm.md`), VRAM residency & `DmaBuf` (`GpuBuf`) leases, `Device` context creation (`RIGHT_DMA`), queue admission, fence completion on `Port`, fault attribution, hang detection, GPU reset & page quarantine | Shader compilers, IR validation as a security boundary, pipeline/descriptor layout, `shader_ir` resource caps |
| **Kyogre Userspace (`std/gpu/*`)** | `shader_ir` compilation (`amd_rdna2`, `amd_rdna3`, `adreno_a7xx`, `spirv10`), pipeline/descriptor layout, packet encoding, cooperative dispatch subdivision (`08-kyogre-toolchain-and-gaps.md`). `BUF_MAX=4`, `TEX_MAX=4`, `UNIF_MAX=64` are strictly library/compiler constraints, **not** kernel ABI limits | Direct MMIO registers, GPUVM page-table mutation, global ring arbitration, hardware reset |

### 3.1 Security Gate — *"GPUVM Is Necessary, Not Sufficient"*

GPUVM/SMMU confines ordinary shader memory loads/stores routed through a context's page tables, but does **not** neutralize privileged command-processor packets, global MMIO/config register writes, cross-engine VMID/context mismatches, or infinite shader hangs.

**Hard Per-Target Admission Gate:** Before Groudon exposes raw userspace packet submission for any `(GPU generation, firmware revision, engine)` tuple, that exact tuple MUST pass three mandatory gates:
1. **Unprivileged-Queue Confinement Proof:** verified hardware filtering of privileged opcodes and global register writes on user-facing queues (CP/MEC/MES).
2. **Fixed Translation Identity:** hardware-enforced, kernel-bound VMID/PASID/ASID per context so userspace packets cannot retarget GPUVM domains.
3. **Adversarial Fault & Reset Suite:** passing automated fault-containment tests (infinite loops, invalid GPUVA faults, malformed packets, illegal opcodes) proving deterministic hang recovery without peer corruption (`09-bringup-milestones-and-verification.md`).

Until a target clears all three gates, the kernel exposes only a **small kernel-checked command subset** (typed compute dispatch / copy ops) or a trusted backend. Per `01-architecture-and-objects.md`, the kernel **snapshots all submission metadata** into kernel-private memory before validation (preventing TOCTOU races) and **never** treats userspace compiler output as a security boundary.

### 3.2 Submission, Wait-Fence & Cancellation Contract

```kyogre
// GpuSubmitDesc.flags bits
const GPU_SUB_CHECKED_SUBSET: u32 = 1 << 0 // kernel-validated command subset
const GPU_SUB_RAW_PACKETS:    u32 = 1 << 1 // gated raw packet stream (requires passing 3-gate proof)

// GpuBufUse.access bits
const GPU_USE_READ:  u32 = 1 << 0
const GPU_USE_WRITE: u32 = 1 << 1

struct GpuBufUse {
    buf_id: u64, // +0x00 context-imported DmaBuf ID
    access: u32, // +0x08 GPU_USE_READ | GPU_USE_WRITE
    _pad:   u32, // +0x0C reserved, must be 0
}
assert GpuBufUse.SIZE == 16

struct GpuSubmitDesc {
    ctx_handle:      Handle, // +0x00 scoped GPU Device context handle (RIGHT_DMA)
    engine_id:       u32,    // +0x08 target compute/copy/gfx engine index
    flags:           u32,    // +0x0C GPU_SUB_* flags
    cmd_buf_id:      u64,    // +0x10 imported DmaBuf ID holding command stream
    cmd_offset:      u32,    // +0x18 byte offset within cmd_buf_id
    cmd_bytes:       u32,    // +0x1C command stream byte length
    uses_ptr:        u64,    // +0x20 user VA of GpuBufUse[uses_len] residency/access list
    wait_fences_ptr: u64,    // +0x28 user VA of u64[wait_fences_len] prerequisite fence IDs
    uses_len:        u32,    // +0x30 count of GpuBufUse entries
    wait_fences_len: u32,    // +0x34 count of prerequisite wait fences
    user_data:       u64,    // +0x38 opaque cookie echoed on Port fence completion
}
assert GpuSubmitDesc.SIZE == 64
```

- **Non-Blocking Wait Fences:** Submissions with unready `wait_fences` remain in kernel software dependency queues and **never** occupy or stall a hardware run queue. Hardware submission begins only after every prerequisite fence signals `OK` (if a prerequisite fails, dependent submissions fail immediately with `ERR_CANCELED` or `ERR_DEVICE_LOST`).
- **Cancellation & Reset Semantics:** `gpu_cancel(ctx, fence_id)` cancels queued work immediately with `ERR_CANCELED` and requests hardware preemption or cooperative dispatch-boundary abort for in-flight work. On watchdog timeout or unrecoverable fault, the kernel resets the offending context/engine, posts `ERR_DEVICE_LOST` to all affected `Port` fences, and quarantines pinned `DmaBuf` pages if hardware fails to quiesce (`03-memory-and-vmm.md`).

### 3.3 Phased GPU Bring-Up (`09-bringup-milestones-and-verification.md`)

| Phase | Target Backend | Architectural Goal & Verification |
| :--- | :--- | :--- |
| **Phase 1 (QEMU / CI)** | VirtIO-GPU 2D + Kyogre CPU compute backend | Exercises the entire `PresentEndpoint`, `DmaBuf`, `GpuSubmitDesc`, `Port` fence, cancellation, and lifetime ABI with zero GPU silicon |
| **Phase 2 (First Silicon)** | One fixed AMD RDNA2/RDNA3 compute engine + pinned firmware | Brings up GPUVM + kernel-checked compute dispatch for Regigigas; unlocks `GPU_SUB_RAW_PACKETS` only after passing the 3-part Security Gate |
| **Phase 3 (Native Display)** | AMD DCN native display engine | Adds direct `DmaBuf` scanout, atomic `modeset_test`/`modeset_commit`, and genuine vblank `PresentationFeedback` |
| **Phase 4 (SoC Port)** | Qualcomm Adreno A7xx (`aarch64`) | Separate SoC port explicitly splitting **Adreno GPU rendering** from the **SoC display controller scanout** via shared `DmaBuf` + SMMU domains |
