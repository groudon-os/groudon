# Groudon

From-scratch, bare-metal monolithic kernel for `x86_64` and `aarch64`, written in Kyogre assembly for the [SharkkHQ](https://github.com/sharkkhq) ecosystem (`kyogre`, `rotom`, `regigigas`).

> **Status:** `M0` + `M1` + `M2` + `M3` complete on first-class `GEX1` (`--emit gex`, `std/gex.asm`, `std/slab.asm`, `std/pe64_exe.asm`, `--no-simd`, `[alias-clobber]`, `G0`–`G5` green: `141/141` x64 & `140/140` arm64 kernel contracts + `23/23` boot contracts proven, `G1 <= 12 KiB` stack proof including AP entry, `12/12` 4-core SMP `ktest --ktest=m3` in ~400 ms + `8/8` live OVMF UEFI `m2` + `7/7` `m1` + `6/6` `[BOOT-FAIL]`) — preparing `M4` (Job-fair scheduler, first Ring-3/EL0 `GEX1` userspace & bare-metal `overseer` PID 1).

---

## Architectural Thesis

> *"Userspace owns the work; the kernel owns the grants. Hardware-shaped capabilities, not hardware control registers."*

Groudon exists to **facilitate building the entire userspace directly on bare metal**, not to sit between software and silicon as a legacy POSIX/Linux compatibility bureaucracy.

- **Preparing work** stays in ordinary userspace memory with native instructions and zero syscalls: rasterizing pixels, assembling GPU command streams, decoding fonts/keymaps, and formatting protocol frames.
- **Authorizing effects** crosses into the kernel through minimal, orthogonal capabilities: submitting DMA, transferring handles, committing persistent storage, enforcing `Job` memory budgets, and managing hardware isolation.
- **Architecture test:** *A backend gets faster without the application changing its contract*—whether **Rotom** moves from UEFI GOP to VirtIO-GPU to native scanout/compositing, or **Regigigas** scales from CPU to RDNA GPU compute and from VirtIO-Blk to NVMe.

---

## Architectural Highlights

- **12 Orthogonal Capabilities:** Explicit per-process `Handle` + rights bitmasks, `Job` resource trees, atomic `proc_spawn`, 18 canonical error codes, zero ambient root authority, and zero POSIX signals (exceptions deliver typed `FaultRecord` packets on a `Port`).
- **True `x86_64` / `aarch64` Parity:** Identical 48-bit canonical virtual layout (`-2 GiB` kernel image), one 192 B `GroudonBootInfo` v1 boot contract, 54 unified syscalls returning `(ret0, ret1)`, and one 128 B read-only `GroudonSysPage` SeqLock clock.
- **Zero-Overcommit VMM & DMA Safety:** Dual-gate admission (`Job` quota + PMM frames) so committed anonymous memory never OOM-faults on touch, `VM_GUARD_BOTH`, RAM-only HHDM, alias-safe W^X (`vmobj_seal_exec`, `0` RWX pages), and `DmaBuf` frame quarantine on unquiesceable hardware loss.
- **Statically Bounded Execution:** `r15`/`x28` pinned `CpuLocal` with mandatory IRQ reload invariant, integer-only kernel (`no_simd` + eager FPU), zero nested IRQs, static `ExFixupTable[]`, and whole-program `kyogre check --contracts` proofs enforcing `stack_max <= 12 KiB` on 16 KiB guarded stacks.
- **Direct Hardware-Shaped Subsystems:** `DisplayLease` vs `PresentEndpoint` over a single 32 B `Surface` ABI, 48 B `InputEvent` with overflow reset, 3-gate zero-libc GPU submission aligned with `shader_ir`, and mediated zero-copy `BlockVolume` SQ/CQ rings.
- **Focused Storage & Userspace Networking:** One native CoW transactional filesystem (`GFS`) with atomic multi-file commits, and zero in-kernel TCP/IP—one restartable userspace `netd` per namespace over `NetQueue` rings.
- **Zero-Dependency Single-Image Build:** Built 100% with `kyogre --emit bin` (`<= 30,000 LOC` v0.1 budget), emitting W^X ELF64 kernel images, PIC UEFI PE32+ loaders, and ~80 ms QEMU direct-boot CI shims with zero external linker or bootloader dependencies.

---

## Key Design Budgets & SharkkHQ Ecosystem

| Budget / Metric | Frozen Target | Enforcement |
| :--- | :---: | :--- |
| **Public Objects / Errors / Syscalls** | `12` / `18` / `54` | Single frozen binary ABI across `x86_64` & `aarch64` (`01`, `05`) |
| **Proven Kernel Stack / Guarded Slot** | `<= 12 KiB` / `16 KiB` | Whole-program `kyogre check --contracts` (`04`, `08`) |
| **v0.1 Kernel Ceiling / RWX Pages** | `<= 30,000 LOC` / `0` | Acyclic `L0`–`L5` DAG & W^X `--emit bin` (`03`, `08`, `10`) |
| **QEMU Direct CI / External Deps** | `~80 ms` / `0` | Native PVH/FDT shims & PIC UEFI PE32+ (`02`, `08`) |

- **`kyogre`:** Compiles the kernel, PIC UEFI loaders, and CI shims via `--emit bin`, enforces stack/SIMD/pin contracts, and supplies audited freestanding `std/` modules.
- **`rotom`:** Runs directly on `DisplayLease`/`PresentEndpoint` (`32 B Surface`), `48 B InputEvent`, `/sys/fonts`, and zero-PTY `Console` without DRM/Wayland/X11/evdev/xkb.
- **`regigigas`:** Runs directly on `VmObj`/`DmaBuf`, mediated `BlockVolume` SQ/CQ rings, and the 3-gate zero-libc GPU compute/graphics boundary aligned with `shader_ir`.

### Explicit v1 Non-Goals

- **No POSIX/Linux emulation:** No `fork()`, ambient root, POSIX signals, PTY/termios line discipline, or `ioctl` sprawl.
- **No hidden kernel bloat:** No memory overcommit / OOM killer, no in-kernel TCP/IP stack, no multi-filesystem VFS matrix, and no external linker or bootloader dependencies.

---

## Specification Suite

Read the full normative index, release gates (`G0`–`G5`), and co-design synthesis in [`docs/spec/README.md`](docs/spec/README.md).

| # | Specification | Focus |
| :---: | :--- | :--- |
| **01** | [Architecture & Capability Object Model](docs/spec/01-architecture-and-objects.md) | 12 objects, handles/rights, `proc_spawn`, 18 error codes |
| **02** | [Boot Protocol & Platform Bring-Up](docs/spec/02-boot-and-platform.md) | `GroudonBootInfo` v1, PIC UEFI PE32+, ~80 ms QEMU shims, SMP |
| **03** | [Memory Model, Virtual Layout & Zero-Overcommit VMM](docs/spec/03-memory-and-vmm.md) | 48-bit VA map, RAM-only HHDM, W^X, `DmaBuf` quarantine, PMM/slab |
| **04** | [Architecture HAL, Traps, Interrupts & SMP Scheduling](docs/spec/04-arch-hal-traps-and-scheduling.md) | Pinned `CpuLocal`, `stack_max <= 12 KiB`, `Job`-fair scheduler, futexes |
| **05** | [Unified Syscall ABI, SysPage, Ports & IPC](docs/spec/05-syscall-abi-ports-and-ipc.md) | 54 syscalls, `GroudonSysPage`, `Port` SQ/CQ rings, IPC & `Console` |
| **06** | [Display Scanout, Input Events & Zero-Libc GPU](docs/spec/06-display-input-and-gpu.md) | `DisplayLease`/`PresentEndpoint`, `Surface`, `InputEvent`, 3-gate GPU |
| **07** | [Storage, Transactional Filesystem & Userspace Networking](docs/spec/07-storage-fs-and-networking.md) | Mediated `BlockVolume`, native CoW `GFS`, `NetQueue` + `netd` |
| **08** | [Kyogre Toolchain Strategy, `std/` Audit & Gap Matrix](docs/spec/08-kyogre-toolchain-and-gaps.md) | `--emit bin`, `L0`–`L5` DAG, `std/` audit, `GAP-K1`..`GAP-K8` |
| **09** | [Hardware Bring-Up Ladder, Milestones & Verification Gates](docs/spec/09-bringup-milestones-and-verification.md) | 5-rung hardware ladder, `M0`–`M8`, `G0`–`G5`, `B1`–`B5`, Defogger CI |
| **10** | [Simplicity, Complexity Budget & Production Hardening](docs/spec/10-simplicity-and-complexity-budget.md) | `<= 30,000 LOC` ceiling, refusal ledger, P0/P1 hardening |
| **11** | [GEX (Groudon Executable) Binary Format (v1)](docs/spec/11-gex-executable-format.md) | Trimmed general-purpose W^X executable format (`GEX1`), bounded extensions, Kyogre `--emit gex` |

---

## Bring-Up Roadmap (`M0`–`M8`)

| Milestone | Exit Deliverable |
| :---: | :--- |
| **`M0`** | **Dual-Arch Higher-Half Heartbeat** — `x86_64` PVH + `aarch64` FDT shims → `kmain` @ `0xFFFF_FFFF_8000_0000`, `GroudonBootInfo` v1, early serial |
| **`M1`** | **Memory, Traps & Static Stack Proofs** — PMM buddy, W^X 4-level VMM, RAM-only HHDM, `VM_GUARD_BOTH`, IDT/`VBAR_EL1`, timers, `ExFixupTable[]`, `G1` `<= 12 KiB` proof, `ktest` |
| **`M2`** | **Self-Contained UEFI Bootloaders** — PIC `BOOTX64.EFI` & `BOOTAA64.EFI` (`std/pe64.asm`) boot identical `groudon.elf` under OVMF/AAVMF with GOP console |
| **`M3`** | **SMP & Pinned `CpuLocal`** — `INIT`–`SIPI`–`SIPI` & PSCI `CPU_ON`, `r15`/`x28` reload invariant, per-CPU magazines/slabs, TLB shootdown IPIs (`G4`) |
| **`M4`** | **Job-Fair Scheduler & First Userspace** — `Job`/`Proc`/`Thread`, `proc_spawn` + ELF64 loader from `initrd.lz4`, `GroudonSysPage`, 54-syscall ABI, `(VmObj, offset)` futexes, `FaultRecord`, `B3` |
| **`M5`** | **Capabilities, Ports, IPC & `Console`** — handle attenuation, zero-drop `Port`, `ChannelEnd`, `ByteStream`, zero-PTY `Console` pairing, `B4` race suite |
| **`M6`** | **Full QEMU I/O, `GFS`, Display & `netd`** — PCIe/MSI-X, VirtIO 1.x suite, `BlockVolume`, `GFS` transactions, `DisplayLease`/`PresentEndpoint`, `netd` 2-guest TAP — **Rotom (`B1`) & Regigigas (`B2`) + `B5`** |
| **`M7`** | **Direct-Hardware Userspace & Hydro Pilot** — mapped SPSC SQ/CQ `Port` rings benchmarked vs `port_submit_batch`; first portable `L2`–`L5` subsystem migrated to Hydro Phase 1b |
| **`M8`** | **Real Silicon Bring-Up & v0.1 Release** — UEFI cold boot on fixed `x86_64` desktop, SBSA `aarch64` board, and fixed AMD RDNA compute/DCN display; all `G0`–`G5` & `B1`–`B5` green |

---

## License

MIT License — see [`LICENSE`](LICENSE).
