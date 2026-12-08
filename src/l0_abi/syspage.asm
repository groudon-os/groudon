// src/l0_abi/syspage.asm — L0 ABI: GroudonSysPage read-only clock & platform page (0 bytes emitted)
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §4

SYSPAGE_MAGIC                = 0x47524f5553595331
SYSPAGE_ABI_VERSION          = 1
SYSPAGE_CLOCK_USERSPACE_SAFE = 1 << 0

struct GroudonSysPage
    // Cache Line 0 (0x00..0x3F): Immutable boot & topology metadata
    magic:           u64
    abi_version:     u32
    arch_id:         u32
    page_size:       u32
    page_shift:      u32
    cpu_count:       u32
    pad0:            u32
    cpu_features:    u64
    mem_total_bytes: u64
    reserved0:       u8[16]
    // Cache Line 1 (0x40..0x7F): SeqLock-guarded monotonic clock calibration
    clock_seq:       u32
    clock_flags:     u32
    tsc_or_cnt_base: u64
    mono_base_ns:    u64
    clock_mult:      u32
    clock_shift:     u32
    reserved1:       u8[32]
end
assert GroudonSysPage.SIZE == 128
assert GroudonSysPage.magic == 0x00
assert GroudonSysPage.abi_version == 0x08
assert GroudonSysPage.arch_id == 0x0c
assert GroudonSysPage.page_size == 0x10
assert GroudonSysPage.page_shift == 0x14
assert GroudonSysPage.cpu_count == 0x18
assert GroudonSysPage.cpu_features == 0x20
assert GroudonSysPage.mem_total_bytes == 0x28
assert GroudonSysPage.clock_seq == 0x40
assert GroudonSysPage.clock_flags == 0x44
assert GroudonSysPage.tsc_or_cnt_base == 0x48
assert GroudonSysPage.mono_base_ns == 0x50
assert GroudonSysPage.clock_mult == 0x58
assert GroudonSysPage.clock_shift == 0x5c
