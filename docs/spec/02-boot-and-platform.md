# 02 — Boot Protocol & Platform Bring-Up

> **Core Invariant:** Regardless of whether Groudon boots via real-hardware UEFI or a fast QEMU direct-boot shim, the kernel enters `kmain` through **one frozen higher-half binary contract (`GroudonBootInfo` v1)** where every non-base pointer is a physical address, UEFI Runtime Services are never touched post-exit, and secondary CPUs are brought up exclusively by the kernel.

---

## 1. Single Higher-Half Kernel Entry Contract

Both boot adapters converge onto one architecture-neutral entry point compiled at the higher-half kernel virtual base (`0xFFFF_FFFF_8000_0000+`):

```kyogre
fn kmain(boot: *const GroudonBootInfo) -> !
```

| Machine State | x86-64 Entry Contract | AArch64 Entry Contract |
| :--- | :--- | :--- |
| **Privilege / Mode** | Ring 0, 64-bit Long Mode (`CR0.PG\|WP`, `CR4.PAE`, `EFER.LME\|NXE`) | `EL1h` (dropped from `EL2` if firmware entered at `EL2`), `MMU` + caches enabled |
| **Argument Register** | `rdi` = HHDM VA of `GroudonBootInfo` (`boot_pa + hhdm_base`) | `x0` = HHDM VA of `GroudonBootInfo` (`boot_pa + hhdm_base`) |
| **Interrupts & CPUs** | Masked (`RFLAGS.IF = 0`), **BSP only** | Masked (`DAIF = 0xF`), **BSP only** |
| **Paging** | 4-level (`PML4`): RAM-only HHDM + W^X kernel + 1-page identity trampoline | 4-level (`4 KiB` granule): `TTBR1_EL1` HHDM + W^X kernel; `TTBR0_EL1` 1-page trampoline |
| **Stack & `.bss`** | Valid ≥16 KiB stack, 16-byte aligned (`rsp % 16 == 8` on call), `.bss` zeroed | Valid ≥16 KiB stack (`SP_EL1`, 16-byte aligned), `.bss` zeroed |

### Why Custom Kyogre Adapters (Bootloader Decision Matrix)

| Criterion | Custom Kyogre Dual-Adapter (Chosen) | Limine | GRUB2 / Multiboot2 |
| :--- | :--- | :--- | :--- |
| **External C Dependencies** | **Zero** (100% Kyogre asm + `std/pe64.asm`) | Large external C codebase | Heavy GNU C/toolchain stack |
| **SharkkHQ Sovereignty** | Full control over ABI, relocs, and bugs | Upstream protocol churn | Legacy x86-biased protocol |
| **UEFI + Fast CI Parity** | Native UEFI PE32+ + ~80 ms QEMU `-kernel` | UEFI/BIOS ISO required (~1–2 s) | Slow ISO/UEFI chain |
| **Verdict** | **LOCKED** | Rejected | Rejected |

---

## 2. Dual Boot Adapters (100% Kyogre Assembly)

### 2.1 Production UEFI PE32+ Loader (`boot/uefi/{x86_64,aarch64}.asm`)

Built directly into `EFI/BOOT/BOOTX64.EFI` and `EFI/BOOT/BOOTAA64.EFI` via `std/pe64.asm` (see `08-kyogre-toolchain-and-gaps.md` for PE32+ emission requirements).

- **Strictly 100% PIC:** All code and read-only references are PC-relative (`rip`-relative on x86-64, `adrp`/`add` on AArch64) with zero absolute data relocations. The PE header still emits a minimal valid `.reloc` directory entry (`IMAGE_DIRECTORY_ENTRY_BASERELOC`, single dummy `IMAGE_REL_BASED_ABSOLUTE` block) so strict real-hardware UEFI loaders accept the image.
- **Load Sequence:**
  1. Open ESP via `EFI_LOADED_IMAGE_PROTOCOL` → `EFI_SIMPLE_FILE_SYSTEM_PROTOCOL`; read `groudon.elf` and `initrd.lz4` into `EfiLoaderData` buffers.
  2. Parse ELF64 `PT_LOAD` segments, allocate page-aligned physical memory (`AllocatePages`), copy segments, and zero `[p_filesz .. p_memsz)`.
  3. Query GOP (`EFI_GRAPHICS_OUTPUT_PROTOCOL`) for linear framebuffer geometry and scan `EFI_SYSTEM_TABLE.ConfigurationTable` for ACPI 2.0 RSDP (`8868E871-...`) and/or FDT (`B1B621D5-...`).
  4. Build initial 4-level page tables: RAM-only HHDM at `0xFFFF_8800_0000_0000`, higher-half kernel with strict W^X permissions (`PF_R|PF_X` RX, `PF_R` RO, `PF_R|PF_W` RW+NX), and a 1-page identity-mapped handoff trampoline.
  5. Execute the `GetMemoryMap()` → normalize into `GroudonMemRegion[]` → `ExitBootServices(image_handle, map_key)` retry loop (re-fetching the map without allocating if `EFI_INVALID_PARAMETER` is returned).
  6. Mask interrupts; on AArch64, if `CurrentEL == EL2`, configure `HCR_EL2.RW = 1`, `CNTHCTL_EL2`, and `SPSR_EL2`, then `eret` to `EL1h`.
  7. Load `CR3` (x86-64) or `MAIR_EL1`/`TCR_EL1`/`TTBR0_EL1`/`TTBR1_EL1` + `SCTLR_EL1.M` (AArch64) via the 1-page identity trampoline and jump to higher-half `kmain`.
- **Hard Rule:** **Zero UEFI Runtime Services calls after `ExitBootServices()`.** Groudon never calls `SetVirtualAddressMap()`, firmware RTC, or EFI variable services; hardware control belongs solely to the kernel.

### 2.2 Fast CI Direct-Boot Shims (`boot/direct/{x86_64_pvh,aarch64_fdt}.asm`)

Designed for ~80 ms QEMU `-kernel` bring-up and automated CI runs (see `09-bringup-milestones-and-verification.md`) while emitting the exact same `GroudonBootInfo` and initial page-table layout as the UEFI loader.

- **`x86_64_pvh.asm` (PVH Direct Boot):** Embeds an ELF note with `XEN_ELFNOTE_PHYS32_ENTRY = 18`. QEMU enters in 32-bit flat protected mode with `ebx = hvm_start_info*`. The shim parses `memmap_paddr`, `rsdp_paddr`, `cmdline_paddr`, and `modlist_paddr` (`initrd.lz4`), builds identical 4-level page tables + `GroudonBootInfo`, enables `PAE`/`LME`/`NXE`/`PG` to enter 64-bit Long Mode, and jumps to `kmain`.
- **`aarch64_fdt.asm` (Linux ARM64 Image Direct Boot):** Prepends the standard 64-byte Linux ARM64 `Image` header (`magic = 0x644D5241`, `text_offset`, `image_size`, little-endian flags). QEMU enters with `x0 = dtb_pa`. The shim performs a minimal read-only FDT scan of `/memory` and `/chosen` (`linux,initrd-start/end`, `bootargs`, `stdout-path`), builds identical 4-level page tables + `GroudonBootInfo`, drops `EL2 → EL1` if required, enables the MMU, and jumps to `kmain`.

---

## 3. `GroudonBootInfo` v1 Binary Contract

> **Address Invariant:** Every address field inside `GroudonBootInfo` (and every `base` in `GroudonMemRegion`) is a **physical address**, except the two architectural virtual bases `hhdm_base` (`0xFFFF_8800_0000_0000`) and `kernel_virt_base` (`0xFFFF_FFFF_8000_0000`). Rebuilding canonical kernel page tables in `M1` (`03-memory-and-vmm.md`) therefore requires **zero pointer rewriting** (`va = pa + hhdm_base`).

```kyogre
const GROUDON_BOOT_MAGIC:   u64 = 0x47524F55444F4E31 // "GROUDON1"
const GROUDON_BOOT_VERSION: u32 = 1
const GROUDON_HHDM_BASE:    u64 = 0xFFFF_8800_0000_0000
const GROUDON_KERNEL_VBASE: u64 = 0xFFFF_FFFF_8000_0000

struct GroudonMemRegion {
    base:  u64, // +0x00  Physical base address (USABLE regions 4 KiB aligned)
    len:   u64, // +0x08  Length in bytes (USABLE regions 4 KiB multiple)
    kind:  u32, // +0x10  Region type (1..8)
    flags: u32, // +0x14  Reserved / cacheability hints (0 in v1)
}
assert GroudonMemRegion.SIZE == 24

struct GroudonFramebuffer {
    phys:   u64, // +0x00  Framebuffer physical base (0 if none)
    size:   u64, // +0x08  Total framebuffer size in bytes
    width:  u32, // +0x10  Visible width in pixels
    height: u32, // +0x14  Visible height in pixels
    pitch:  u32, // +0x18  Bytes per scanline
    format: u16, // +0x1C  0=NONE, 1=XRGB8888, 2=XBGR8888
    bpp:    u16, // +0x1E  Bits per pixel (32 for v1 formats)
}
assert GroudonFramebuffer.SIZE == 32

struct GroudonBootInfo {
    magic:            u64,                // +0x00  GROUDON_BOOT_MAGIC
    version:          u32,                // +0x08  1
    size:             u32,                // +0x0C  192 (0xC0)
    flags:            u64,                // +0x10  Boot capability / source bitmask
    hhdm_base:        u64,                // +0x18  0xFFFF_8800_0000_0000 (VA)
    kernel_phys_base: u64,                // +0x20  Kernel image physical load base
    kernel_virt_base: u64,                // +0x28  0xFFFF_FFFF_8000_0000 (VA)
    kernel_size:      u64,                // +0x30  Kernel image size (4 KiB aligned)
    mmap_phys:        u64,                // +0x38  PA of GroudonMemRegion array
    mmap_count:       u32,                // +0x40  Number of entries in mmap
    mmap_entry_size:  u32,                // +0x44  Must equal GroudonMemRegion.SIZE (24)
    rsdp_phys:        u64,                // +0x48  ACPI RSDP PA (0 if absent)
    dtb_phys:         u64,                // +0x50  Flattened Device Tree PA (0 if absent)
    dtb_size:         u64,                // +0x58  DTB blob size in bytes
    initrd_phys:      u64,                // +0x60  initrd.lz4 PA (0 if absent)
    initrd_size:      u64,                // +0x68  initrd.lz4 size in bytes
    cmdline_phys:     u64,                // +0x70  UTF-8 command line PA (0 if absent)
    cmdline_len:      u64,                // +0x78  Command line length (excl. NUL)
    uart_addr:        u64,                // +0x80  Early UART PIO port or MMIO PA
    uart_kind:        u32,                // +0x88  0=NONE, 1=NS16550_PIO, 2=NS16550_MMIO, 3=PL011
    bsp_hw_id:        u32,                // +0x8C  BSP LAPIC/x2APIC ID or MPIDR Aff[2:0]
    timer_freq_hz:    u64,                // +0x90  Known timer frequency (0 = discover in HAL)
    reserved0:        u64,                // +0x98  Must be 0 in v1
    fb:               GroudonFramebuffer, // +0xA0  Linear framebuffer descriptor (32 bytes)
}
assert GroudonBootInfo.SIZE == 192 // 0xC0 = 3 x 64-byte cache lines
```

### Region Kinds, Flags & Normalization Rules

| `GroudonMemRegion.kind` | Value | Ownership / Lifecycle |
| :--- | :---: | :--- |
| `USABLE` | `1` | General RAM; 4 KiB page-aligned; handed immediately to PMM |
| `RESERVED` | `2` | Firmware/hardware reserved; never allocated |
| `ACPI_RECLAIM` | `3` | Static ACPI tables; reclaimable after platform discovery completes |
| `ACPI_NVS` | `4` | Firmware non-volatile storage; never reclaimed |
| `MMIO` | `5` | Device MMIO aperture; excluded from HHDM RAM map (`03-memory-and-vmm.md`) |
| `BOOT_RECLAIM` | `6` | Bootloader page tables, `GroudonBootInfo`, `mmap`, `initrd` scratch; reclaimed late |
| `KERNEL_IMAGE` | `7` | Loaded kernel ELF segments; permanently reserved |
| `FRAMEBUFFER` | `8` | Linear GOP/display aperture; mapped Write-Combining (`WC`) on demand |

- **`GroudonBootInfo.flags` bits:** `bit 0` = `BOOT_FLAG_UEFI` (`0` = direct CI shim), `bit 1` = `BOOT_FLAG_ACPI`, `bit 2` = `BOOT_FLAG_DTB`, `bit 3` = `BOOT_FLAG_FB`, `bit 4` = `BOOT_FLAG_UART_MMIO`, `bit 5` = `BOOT_FLAG_PSCI_HVC` (`0` = `smc #0`, `1` = `hvc #0`).
- **Memory Map Invariants:** Adapters MUST emit `mmap` sorted strictly ascending by `base`, non-overlapping, with adjacent identical regions coalesced where safe and every `USABLE` region trimmed inward to 4 KiB page boundaries.

---

## 4. Minimal Platform Discovery Subset & Early Debug Serial

Groudon v1 implements a **static-table-only** discovery layer — **no AML interpreter** is included in v1.

| Architecture | Source | Minimal Required Tables / Nodes | Discovered Hardware |
| :--- | :--- | :--- | :--- |
| **x86-64** | ACPI (`rsdp_phys`) | `RSDP` → `XSDT`/`RSDT` → `MADT`, `MCFG`, `HPET`, `FADT`; plus `DMAR` (VT-d) / `IVRS` (AMD-Vi) at IOMMU milestone | LAPIC base, CPU LAPIC/x2APIC IDs, IOAPICs, ISO overrides, PCIe ECAM ranges, timer/reset info, IOMMU units |
| **AArch64 (DTB)** | FDT (`dtb_phys`) | `/memory`, `/cpus`, `/psci`, `/intc`, `/timer`, `/pcie`, `/chosen` | RAM banks, MPIDR + `enable-method`, PSCI conduit, GICv3 GICD/GICR/GITS, architected timer PPIs, ECAM + MSI map, `initrd`/`bootargs`/`stdout-path` |
| **AArch64 (SBSA)** | ACPI (`rsdp_phys`) | `RSDP` → `XSDT` → `MADT` (GICC/GICD/GICR/GITS), `MCFG`, `GTDT`, `IORT` | GICv3 topology, PCIe ECAM, generic timer IRQs, SMMUv3 & ITS mappings |

- **Early Debug Serial:** Initialized as the first operation inside `kmain` — **before PMM or canonical VMM bring-up** — using `uart_addr`/`uart_kind` (`NS16550` PIO `0x3F8` or MMIO on x86-64; `PL011` MMIO `0x0900_0000` or FDT/SPCR address on AArch64). Early MMIO UARTs use a single temporary Device-nGnRnE / UC mapping in the kernel fixmap slot.

---

## 5. Kernel-Owned SMP Bring-Up

Boot adapters ALWAYS enter `kmain` on the BSP alone. Secondary CPU bring-up occurs only after the kernel initializes the PMM, canonical VMM (`03-memory-and-vmm.md`), interrupt controller, and per-CPU `CpuLocal` structs plus guarded kernel stacks (`04-arch-hal-traps-and-scheduling.md`).

- **x86-64 (`INIT`–`SIPI`–`SIPI`):**
  1. Reserve and copy a 1-page `bits 16/32/64` AP trampoline below `1 MiB` (default `0x0000_8000`, excluded from PMM `USABLE` pages).
  2. Write canonical `CR3` PA, target `ap_entry` VA, AP guarded stack top VA, and `CpuLocal` VA into the trampoline mailbox; execute a release fence.
  3. Send LAPIC `INIT` IPI → wait `10 ms` → `SIPI` (`vector = trampoline_pa >> 12`) → wait `200 µs` → second `SIPI`.
  4. AP transitions Real → Protected → Long Mode, loads canonical `CR3`, installs GDT/IDT/TSS and `IA32_GS_BASE` (`CpuLocal`), initializes its local APIC + timer, signals atomic `online = 1`, and enters the scheduler.
- **AArch64 (PSCI `CPU_ON`):**
  1. Populate per-AP `ApBootInfo` (canonical `TTBR1_EL1`, temporary identity `TTBR0_EL1`, guarded stack VA, `CpuLocal` VA, `ap_entry` VA) and clean its cache lines to Point of Coherency (`dc cvac` + `dsb sy`).
  2. Invoke PSCI `CPU_ON` (`0xC400_0003`) via `hvc #0` or `smc #0` (per `BOOT_FLAG_PSCI_HVC`) with `x1 = target_mpidr`, `x2 = ap_trampoline_pa`, `x3 = ap_boot_info_pa`.
  3. AP drops `EL2 → EL1` if entered at `EL2`, configures `MAIR_EL1`/`TCR_EL1`, loads `TTBR1_EL1` + temporary `TTBR0_EL1`, enables the MMU, jumps to higher-half `ap_entry`, installs `VBAR_EL1` and `TPIDR_EL1` (`CpuLocal`), clears `TTBR0_EL1`, initializes its GICR redistributor + architected timer, and signals atomic `online = 1`.

---

## 6. Entry Validation, Failure & Reclaim Rules

### Boot Contract Validation (Pre-PMM)

Immediately after bringing up early serial, `kmain` validates `GroudonBootInfo` and halts with a structured `[BOOT-FAIL]` code on any mismatch:

1. `magic == GROUDON_BOOT_MAGIC`, `version == 1`, `size == GroudonBootInfo.SIZE` (`192`), `reserved0 == 0`.
2. `hhdm_base == GROUDON_HHDM_BASE`, `kernel_virt_base == GROUDON_KERNEL_VBASE`; `kernel_phys_base` and `kernel_size` are non-zero and 4 KiB aligned.
3. `mmap_count > 0`, `mmap_entry_size == GroudonMemRegion.SIZE` (`24`), all entries sorted strictly ascending by `base` with zero overlaps, and every `USABLE` region 4 KiB page-aligned.
4. At least one discovery source present (`rsdp_phys != 0` or `dtb_phys != 0`).

### Memory Reclaim Discipline

- **`BOOT_RECLAIM` (`kind = 6`):** Withheld from PMM free lists during early bring-up. Reclaimed **only after** (a) canonical kernel page tables are active (`CR3`/`TTBR1_EL1` switched and the 1-page identity trampoline unmapped), (b) `cmdline` and platform tables are copied or parsed, and (c) `initrd.lz4` has been decompressed into kernel memory or mounted.
- **`ACPI_RECLAIM` (`kind = 3`):** Reclaimed only after static ACPI discovery (`MADT`, `MCFG`, `HPET`/`FADT`/`GTDT`, `DMAR`/`IVRS`/`IORT`) has extracted all required descriptors into kernel structures.

### Cross-References

- Canonical HHDM, W^X kernel mappings, and PMM bootstrap: `03-memory-and-vmm.md`
- `CpuLocal`, guarded stacks, trap vectors, APIC/GICv3, and timers: `04-arch-hal-traps-and-scheduling.md`
- Kyogre `std/pe64.asm`, PIC rules, and assembler milestones: `08-kyogre-toolchain-and-gaps.md`
- `M0`–`M1` boot bring-up gates and ~80 ms QEMU CI verification: `09-bringup-milestones-and-verification.md`
