// src/l0_abi/boot_info.asm — L0 ABI: GroudonBootInfo v1 binary contract (0 bytes emitted)
// Spec: docs/spec/02-boot-and-platform.md §3

GROUDON_BOOT_MAGIC      = 0x47524f55444f4e31
GROUDON_BOOT_VERSION    = 1

// ---- GroudonBootInfo.flags ----
BOOT_FLAG_UEFI          = 1 << 0
BOOT_FLAG_ACPI          = 1 << 1
BOOT_FLAG_DTB           = 1 << 2
BOOT_FLAG_FB            = 1 << 3
BOOT_FLAG_UART_MMIO     = 1 << 4
BOOT_FLAG_PSCI_HVC      = 1 << 5

// ---- GroudonMemRegion.kind ----
MEM_REGION_USABLE       = 1
MEM_REGION_RESERVED     = 2
MEM_REGION_ACPI_RECLAIM = 3
MEM_REGION_ACPI_NVS     = 4
MEM_REGION_MMIO         = 5
MEM_REGION_BOOT_RECLAIM = 6
MEM_REGION_KERNEL_IMAGE = 7
MEM_REGION_FRAMEBUFFER  = 8

// ---- Early UART Kinds ----
UART_KIND_NONE          = 0
UART_KIND_NS16550_PIO   = 1
UART_KIND_NS16550_MMIO  = 2
UART_KIND_PL011         = 3

// ---- Framebuffer Pixel Formats ----
FB_FMT_NONE             = 0
FB_FMT_XRGB8888         = 1
FB_FMT_XBGR8888         = 2

// ---- Memory Map Entry (24 bytes) ----
struct GroudonMemRegion
    base:  u64
    len:   u64
    kind:  u32
    flags: u32
end
assert GroudonMemRegion.SIZE == 24
assert GroudonMemRegion.base == 0x00
assert GroudonMemRegion.len == 0x08
assert GroudonMemRegion.kind == 0x10
assert GroudonMemRegion.flags == 0x14

// ---- Linear Framebuffer Descriptor (32 bytes) ----
struct GroudonFramebuffer
    phys:   u64
    size:   u64
    width:  u32
    height: u32
    pitch:  u32
    format: u16
    bpp:    u16
end
assert GroudonFramebuffer.SIZE == 32
assert GroudonFramebuffer.phys == 0x00
assert GroudonFramebuffer.size == 0x08
assert GroudonFramebuffer.width == 0x10
assert GroudonFramebuffer.height == 0x14
assert GroudonFramebuffer.pitch == 0x18
assert GroudonFramebuffer.format == 0x1c
assert GroudonFramebuffer.bpp == 0x1e

// ---- Frozen Higher-Half Boot Contract (192 bytes = 3 x 64-byte cache lines) ----
struct GroudonBootInfo
    magic:            u64
    version:          u32
    size:             u32
    flags:            u64
    hhdm_base:        u64
    kernel_phys_base: u64
    kernel_virt_base: u64
    kernel_size:      u64
    mmap_phys:        u64
    mmap_count:       u32
    mmap_entry_size:  u32
    rsdp_phys:        u64
    dtb_phys:         u64
    dtb_size:         u64
    initrd_phys:      u64
    initrd_size:      u64
    cmdline_phys:     u64
    cmdline_len:      u64
    uart_addr:        u64
    uart_kind:        u32
    bsp_hw_id:        u32
    timer_freq_hz:    u64
    reserved0:        u64
    fb:               u8[32]
end
assert GroudonBootInfo.SIZE == 192
assert GroudonBootInfo.magic == 0x00
assert GroudonBootInfo.version == 0x08
assert GroudonBootInfo.size == 0x0c
assert GroudonBootInfo.flags == 0x10
assert GroudonBootInfo.hhdm_base == 0x18
assert GroudonBootInfo.kernel_phys_base == 0x20
assert GroudonBootInfo.kernel_virt_base == 0x28
assert GroudonBootInfo.kernel_size == 0x30
assert GroudonBootInfo.mmap_phys == 0x38
assert GroudonBootInfo.mmap_count == 0x40
assert GroudonBootInfo.mmap_entry_size == 0x44
assert GroudonBootInfo.rsdp_phys == 0x48
assert GroudonBootInfo.dtb_phys == 0x50
assert GroudonBootInfo.dtb_size == 0x58
assert GroudonBootInfo.initrd_phys == 0x60
assert GroudonBootInfo.initrd_size == 0x68
assert GroudonBootInfo.cmdline_phys == 0x70
assert GroudonBootInfo.cmdline_len == 0x78
assert GroudonBootInfo.uart_addr == 0x80
assert GroudonBootInfo.uart_kind == 0x88
assert GroudonBootInfo.bsp_hw_id == 0x8c
assert GroudonBootInfo.timer_freq_hz == 0x90
assert GroudonBootInfo.reserved0 == 0x98
assert GroudonBootInfo.fb == 0xa0
