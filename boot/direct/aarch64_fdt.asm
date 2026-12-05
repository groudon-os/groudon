// boot/direct/aarch64_fdt.asm — Fast QEMU virt Linux ARM64 Image direct-boot shim
// Embeds build/groudon-arm64.gex via incbin, parses FDT, drops EL2->EL1 if needed,
// validates & loads GEX1 via std/gex.asm, builds RAM-only HHDM + W^X kernel + Device-nGnRnE UART fixmap
// + 1-page TTBR0 trampoline via boot_pt.asm, populates GroudonBootInfo v1, and enters kmain(x0).
// Spec: docs/spec/02-boot-and-platform.md §2.2, 11-gex-executable-format.md

import "std/hash/crc32c.asm" as crc
import "std/gex.asm" as sgex
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt

org 0

FDT_BEGIN_NODE  = 1
FDT_END_NODE    = 2
FDT_PROP        = 3
FDT_NOP         = 4
FDT_END         = 9

BOOT_MMAP_CAP   = 64
PT_POOL_PAGES   = 96
DEFAULT_PL011   = 0x09000000

// ---- 64-byte Standard Linux ARM64 Image Header (100% PIC) ----
img_start:
    b a64_entry
    nop
    qword 0                                 // text_offset
    qword img_mem_end - img_start           // image_size (includes trailing scratch/BSS)
    qword 0x0a                              // flags: LE, 4 KiB pages, anywhere placement
    qword 0, 0, 0
    dword 0x644d5241                        // magic "ARM\x64"
    dword 0
assert ($ - img_start) == 64

// ---- Early Entry: Mask IRQs, Drop EL2 -> EL1h, Zero BSS, Call a64_main ----
align 4
a64_entry:
    msr daifset, 0xf
    mov x19, x0

    // Drop EL2 -> EL1h when firmware enters at EL2 (using named EL2/EL1 sysregs)
    mrs x1, currentel
    ubfx x1, x1, 2, 2
    cmp x1, 2
    b.ne .at_el1
    mov x1, 0x80000000
    msr hcr_el2, x1
    mov x1, 3
    msr cnthctl_el2, x1
    msr cntvoff_el2, xzr
    msr cptr_el2, xzr
    movz x1, 0x0800
    movk x1, 0x30d0, lsl 16
    msr sctlr_el1, x1
    adr x1, boot_stack_top
    msr sp_el1, x1
    mov x1, 0x3c5
    msr spsr_el2, x1
    adr x1, .at_el1
    msr elr_el2, x1
    isb
    eret

.at_el1:
    adr x1, boot_stack_top
    mov sp, x1
    msr cpacr_el1, xzr                      // trap FP/SIMD in M0
    isb

    adr x1, img_file_end
    adr x2, img_mem_end
.zero_bss:
    cmp x1, x2
    b.hs .bss_done
    str xzr, [x1], 8
    b .zero_bss
.bss_done:
    mov x0, x19
    bl a64_main
    movz w0, 0x0008
    movk w0, 0x8400, lsl 16                 // PSCI SYSTEM_OFF
    hvc 0
.halt:
    wfi
    b .halt

emit crc.text
emit sgex.text
emit gl.text
emit bpt.text

// ---- Minimal Read-Only Big-Endian FDT Scanner ----
// fdt_scan(x0=dtb_pa, x1=mmap_arr) -> x0=mmap_cnt (0 on error)
align 4
fdt_scan:
    stp x29, x30, [sp, -80]!
    stp x19, x20, [sp, 16]
    stp x21, x22, [sp, 32]
    stp x23, x24, [sp, 48]
    stp x25, x26, [sp, 64]

    mov x19, x0
    mov x20, x1
    mov x21, 0
    cbz x19, .fail

    ldr w9, [x19, 0]
    rev w9, w9
    movz w10, 0xfeed
    movk w10, 0xd00d, lsl 16
    cmp w9, w10
    b.ne .fail

    ldr w9, [x19, 4]
    rev w9, w9
    adr x10, boot_info
    str x9, [x10, bi.GroudonBootInfo.dtb_size]

    ldr w22, [x19, 8]
    rev w22, w22
    add x22, x19, x22
    ldr w23, [x19, 12]
    rev w23, w23
    add x23, x19, x23
    mov x24, 0                              // depth
    mov x25, 0                              // kind: 1=memory, 2=chosen, 3=psci, 4=pl011
    mov x26, 0                              // initrd_start

.tok:
    ldr w9, [x22], 4
    rev w9, w9
    cmp w9, FDT_END
    b.eq .done
    cmp w9, FDT_NOP
    b.eq .tok
    cmp w9, FDT_END_NODE
    b.ne .chk_begin
    sub x24, x24, 1
    cmp x24, 1
    b.hi .tok
    mov x25, 0
    b .tok

.chk_begin:
    cmp w9, FDT_BEGIN_NODE
    b.ne .chk_prop
    add x24, x24, 1
    cmp x24, 2
    b.ne .skip_name
    ldrb w10, [x22, 0]
    ldrb w11, [x22, 1]
    mov x25, 0
    cmp w10, 'm'
    b.eq .m_mem
    cmp w10, 'c'
    b.eq .m_ch
    cmp w10, 'p'
    b.ne .skip_name
    cmp w11, 's'
    csel x25, xzr, x25, ne
    mov x14, 3
    csel x25, x14, x25, eq
    cmp w11, 'l'
    mov x14, 4
    csel x25, x14, x25, eq
    b .skip_name
.m_mem:
    cmp w11, 'e'
    mov x14, 1
    csel x25, x14, x25, eq
    b .skip_name
.m_ch:
    cmp w11, 'h'
    mov x14, 2
    csel x25, x14, x25, eq
.skip_name:
    ldrb w10, [x22], 1
    cbnz w10, .skip_name
    add x22, x22, 3
    and x22, x22, -4
    b .tok

.chk_prop:
    cmp w9, FDT_PROP
    b.ne .fail
    ldr w10, [x22], 4
    rev w10, w10                            // len
    ldr w11, [x22], 4
    rev w11, w11                            // nameoff
    add x12, x23, x11
    mov x13, x22
    add x14, x10, 3
    and x14, x14, -4
    add x22, x22, x14

    cmp x25, 1
    b.eq .p_mem
    cmp x25, 2
    b.eq .p_chosen
    cmp x25, 3
    b.eq .p_psci
    cmp x25, 4
    b.eq .p_pl011
    b .tok

    // Read-only FDT scan of /memory, /chosen, /psci, /pl011 (100% PIC, big-endian)
.p_mem:
    ldrb w14, [x12, 0]
    cmp w14, 'r'
    b.ne .tok
    ldrb w14, [x12, 3]
    cbnz w14, .tok
    mov w14, w10
.mem_pair:
    cmp w14, 16
    b.lo .tok
    cmp x21, BOOT_MMAP_CAP
    b.hs .tok
    bl fdt_u64_be
    mov x2, x0
    add x13, x13, 8
    bl fdt_u64_be
    add x13, x13, 8
    mov x4, bi.GroudonMemRegion.SIZE
    madd x4, x21, x4, x20
    stp x2, x0, [x4, bi.GroudonMemRegion.base]
    mov w5, bi.MEM_REGION_USABLE
    stp w5, wzr, [x4, bi.GroudonMemRegion.kind]
    add x21, x21, 1
    sub w14, w14, 16
    b .mem_pair

.p_chosen:
    ldrb w14, [x12, 0]
    cmp w14, 'b'
    b.ne .p_initrd
    adr x0, boot_cmdline
    mov x1, 0
.cp_cmd:
    cmp x1, x10
    b.hs .cp_end
    cmp x1, 511
    b.hs .cp_end
    ldrb w2, [x13, x1]
    strb w2, [x0, x1]
    cbz w2, .cp_end
    add x1, x1, 1
    b .cp_cmd
.cp_end:
    strb wzr, [x0, x1]
    cbz x1, .tok
    adr x2, boot_info
    str x0, [x2, bi.GroudonBootInfo.cmdline_phys]
    str x1, [x2, bi.GroudonBootInfo.cmdline_len]
    b .tok

.p_initrd:
    cmp w14, 'l'
    b.ne .tok
    ldrb w14, [x12, 13]
    cmp w14, 's'
    b.eq .ird_s
    cmp w14, 'e'
    b.ne .tok
    bl fdt_u32_or_u64
    cmp x0, x26
    b.ls .tok
    sub x1, x0, x26
    adr x2, boot_info
    str x26, [x2, bi.GroudonBootInfo.initrd_phys]
    str x1, [x2, bi.GroudonBootInfo.initrd_size]
    b .tok
.ird_s:
    bl fdt_u32_or_u64
    mov x26, x0
    b .tok

.p_psci:
    ldrb w14, [x12, 0]
    cmp w14, 'm'
    b.ne .tok
    ldrb w14, [x13, 0]
    cmp w14, 'h'
    b.ne .tok
    adr x0, boot_info
    ldr x1, [x0, bi.GroudonBootInfo.flags]
    orr x1, x1, bi.BOOT_FLAG_PSCI_HVC
    str x1, [x0, bi.GroudonBootInfo.flags]
    b .tok

.p_pl011:
    ldrb w14, [x12, 0]
    cmp w14, 'r'
    b.ne .tok
    cmp w10, 8
    b.lo .tok
    bl fdt_u64_be
    adr x2, boot_info
    str x0, [x2, bi.GroudonBootInfo.uart_addr]
    b .tok

.done:
    mov x0, x21
    b .exit
.fail:
    mov x0, 0
.exit:
    ldp x25, x26, [sp, 64]
    ldp x23, x24, [sp, 48]
    ldp x21, x22, [sp, 32]
    ldp x19, x20, [sp, 16]
    ldp x29, x30, [sp], 80
    ret

align 4
fdt_u32_or_u64:
    cmp w10, 8
    b.eq fdt_u64_be
    ldr w0, [x13, 0]
    rev w0, w0
    ret
fdt_u64_be:
    ldr w0, [x13, 0]
    rev w0, w0
    ldr w1, [x13, 4]
    rev w1, w1
    orr x0, x1, x0, lsl 32
    ret

// ---- Main AArch64 Loader (portable do ... end + shared boot_pt.asm) ----
align 4
a64_main:
    do
        let in_dtb @ abi.arg0
        let dtb @ abi.s0, cnt @ abi.s1, kphys @ abi.s2, ttbr0 @ abi.s3, ttbr1 @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ksize: u64, entry_va: u64), align 16
            dtb = in_dtb

            // Init PtPool & default boot_info
            addr.near @a0, pt_pool_desc
            addr.near @a1, pt_pool
            mem64[a0 + bpt.PtPool.cur] = a1
            addr.near @a1, pt_pool_end
            mem64[a0 + bpt.PtPool.endp] = a1

            addr.near @a0, boot_info
            t0 = bi.BOOT_FLAG_DTB | bi.BOOT_FLAG_UART_MMIO
            mem64[a0 + bi.GroudonBootInfo.flags] = t0
            movi @t0, DEFAULT_PL011
            mem64[a0 + bi.GroudonBootInfo.uart_addr] = t0
            t0 = bi.UART_KIND_PL011
            mem32[a0 + bi.GroudonBootInfo.uart_kind] = t0:32
            mem64[a0 + bi.GroudonBootInfo.dtb_phys] = dtb

            // Scan FDT & normalize RAM banks
            a0 := dtb
            addr.near @a1, boot_mmap
            invoke fdt_scan
            if r0 == 0 then
                goto .fail
            end
            addr.near @a0, boot_mmap
            a1 := r0
            invoke gl.mmap_normalize
            cnt := r0

            // Carve shim+BSS & DTB -> BOOT_RECLAIM
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            addr.near @a3, img_start
            addr.near @a4, img_mem_end
            a4 -= a3
            a4 += typ.PAGE_OFFSET_MASK
            movi @t0, typ.PAGE_MASK
            a4 &= t0
            a5 = bi.MEM_REGION_BOOT_RECLAIM
            invoke gl.mmap_carve
            cnt := r0

            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            movi @t0, typ.PAGE_MASK
            a3 = dtb
            a3 &= t0
            addr.near @a4, boot_info
            a4 = mem64[a4 + bi.GroudonBootInfo.dtb_size]
            a4 += dtb
            a4 += typ.PAGE_OFFSET_MASK
            a4 &= t0
            a4 -= a3
            a5 = bi.MEM_REGION_BOOT_RECLAIM
            invoke gl.mmap_carve
            cnt := r0

            // Validate & load embedded GEX1 kernel via std/gex.asm, and carve KERNEL_IMAGE
            addr.near @a0, embedded_kernel_gex
            movi @a1, embedded_kernel_gex_end - embedded_kernel_gex
            addr.near @a2, boot_mmap
            a3 := cnt
            addr.near @a4, gex_info
            addr.near @a5, img_mem_end
            a5 += typ.PAGE_OFFSET_MASK
            movi @t0, typ.PAGE_MASK
            a5 &= t0
            invoke gl.gex_load_kernel
            if r0 == 0 then
                goto .fail
            end
            cnt := r0
            kphys := r1
            addr.near @a0, gex_info
            a1 = mem64[a0 + sgex.GexInfo.image_span]
            mem64[stack + frame.ksize] = a1
            a1 = mem64[a0 + sgex.GexInfo.image_base]
            t0 = mem64[a0 + sgex.GexInfo.entry_rva]
            a1 += t0
            mem64[stack + frame.entry_va] = a1

            // Build TTBR0 (1-page trampoline) & TTBR1 (HHDM + W^X kernel + Device UART fixmap)
            addr.near @a0, pt_pool_desc
            invoke bpt.pt_alloc_page
            if r0 == 0 then
                goto .fail
            end
            ttbr0 := r0
            addr.near @a0, pt_pool_desc
            invoke bpt.pt_alloc_page
            if r0 == 0 then
                goto .fail
            end
            ttbr1 := r0

            addr.near @a0, pt_pool_desc
            a1 := ttbr1
            addr.near @a2, boot_mmap
            a3 := cnt
            invoke bpt.pt_map_hhdm

            addr.near @a0, pt_pool_desc
            a1 := ttbr1
            addr.near @a2, embedded_kernel_gex
            a3 := kphys
            invoke bpt.pt_map_kernel

            // Map early PL011 UART page at GROUDON_EARLY_UART_VA (Device-nGnRnE)
            addr.near @a0, pt_pool_desc
            a1 := ttbr1
            movi @a2, typ.GROUDON_EARLY_UART_VA
            addr.near @a3, boot_info
            a3 = mem64[a3 + bi.GroudonBootInfo.uart_addr]
            movi @t0, typ.PAGE_MASK
            a3 &= t0
            a4 = typ.PAGE_SIZE
            movi @a5, bpt.PT_DEV_LEAF
            invoke bpt.pt_map_range

            // Map 1-page identity handoff trampoline in TTBR0
            addr.near @a0, pt_pool_desc
            a1 := ttbr0
            addr.near @a2, handoff_trampoline_page
            a3 := a2
            a4 = typ.PAGE_SIZE
            movi @a5, bpt.PT_TRAMP_LEAF
            invoke bpt.pt_map_range

            // Finalize GroudonBootInfo v1 via shared boot_finalize_info + optional fault injection
            addr.near @a0, boot_info
            a1 := kphys
            a2 = mem64[stack + frame.ksize]
            addr.near @a3, boot_mmap
            a4 := cnt
            invoke bpt.boot_finalize_info

            addr.near @a0, boot_info
            movi @t0, typ.GROUDON_HHDM_BASE
            a1 = a0
            a1 += t0
            addr.near @a2, boot_mmap
            a3 = BOOT_INJECT_FAULT
            invoke bpt.boot_inject_fault
            a0 := r0                        // boot_va
            movi @t0, typ.GROUDON_HHDM_BASE
            addr.near @a1, high_kstack_top
            a1 += t0                        // high_kstack_top VA
            a2 = mem64[stack + frame.entry_va]
            if_arch aarch64
                mrs x10, cntfrq_el0
                adr x11, boot_info
                str x10, [x11, bi.GroudonBootInfo.timer_freq_hz]
                mrs x10, mpidr_el1
                and w10, w10, 0x00ffffff
                str w10, [x11, bi.GroudonBootInfo.bsp_hw_id]

                movz x10, 0x44ff
                msr mair_el1, x10
                mrs x10, id_aa64mmfr0_el1
                and x11, x10, 0xf
                cmp x11, 5
                b.ls .ips_ok
                mov x11, 5
            .ips_ok:
                lsl x11, x11, 32
                ubfx x12, x10, 4, 4
                cmp x12, 2
                b.ne .asid8
                orr x11, x11, (1 << 36)
            .asid8:
                movz x12, 0x3510
                movk x12, 0xb510, lsl 16
                orr x11, x11, x12
                msr tcr_el1, x11
                msr ttbr0_el1, @ttbr0
                msr ttbr1_el1, @ttbr1
                dsb ishst
                ic iallu
                tlbi vmalle1
                dsb nsh
                isb
                b handoff_trampoline
            elseif_arch x86
            end
        .fail:
        end
        ret
    end

// ---- Single 4 KiB Identity-Mapped TTBR0 Handoff Trampoline ----
align 4096
handoff_trampoline_page:
handoff_trampoline:
    mrs x3, sctlr_el1
    orr x3, x3, 1
    orr x3, x3, (1 << 2)
    orr x3, x3, (1 << 12)
    msr sctlr_el1, x3
    isb
    mov sp, x1
    br x2
assert ($ - handoff_trampoline_page) <= 4096

align 8
emit crc.rodata

align 4096
embedded_kernel_gex:
    incbin "groudon-arm64.gex"
embedded_kernel_gex_end:

align 8
img_file_end:

region a64_bss, nobits, align=4096
    pt_pool:         reserve u8[PT_POOL_PAGES * 4096]
    pt_pool_end:     reserve u8[0]
    boot_stack:      reserve u8[16384]
    boot_stack_top:  reserve u8[0]
    high_kstack:     reserve u8[16384]
    high_kstack_top: reserve u8[0]
    pt_pool_desc:    reserve u8[16]
    boot_info:       reserve u8[192]
    gex_info:        reserve u8[128]
    boot_mmap:       reserve u8[BOOT_MMAP_CAP * 24]
    boot_cmdline:    reserve u8[512]
    img_mem_end:     reserve u8[0]
end
emit a64_bss
