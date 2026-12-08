// boot/uefi/uefi_common.asm — Portable 100% PIC UEFI Boot Services loader core (x86_64 + aarch64)
// Shared by boot/uefi/x86_64.asm (BOOTX64.EFI) and boot/uefi/aarch64.asm (BOOTAA64.EFI).
// Strict Boot-Services-only: ZERO UEFI Runtime Services pointers read or invoked.

import "std/gex.asm" as sgex
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "boot/common/gex_load.asm" as gl
import "boot/common/boot_pt.asm" as bpt

if_arch x86
    bits 64
    UEFI_IS_ARM64 = 0
elseif_arch aarch64
    UEFI_IS_ARM64 = 1
end

// ---- UEFI 64-bit Table & Protocol Offsets ----
EFI_ST_BOOT_SERVICES    = 0x60
EFI_ST_NUM_TABLES       = 0x68
EFI_ST_CONFIG_TABLE     = 0x70
EFI_BS_ALLOC_PAGES      = 0x28
EFI_BS_GET_MMAP         = 0x38
EFI_BS_HANDLE_PROTO     = 0x98
EFI_BS_EXIT_BS          = 0xe8
EFI_BS_SET_WATCHDOG     = 0x100
EFI_BS_LOCATE_HBUF      = 0x138
EFI_BS_LOCATE_PROTO     = 0x140
EFI_LI_DEVICE_HANDLE    = 0x18
EFI_SFS_OPEN_VOLUME     = 0x08
EFI_FILE_OPEN           = 0x08
EFI_FILE_CLOSE          = 0x10
EFI_FILE_READ           = 0x20
EFI_FILE_GET_INFO       = 0x40
EFI_GOP_MODE            = 0x18
EFI_ALLOC_MAX_ADDR      = 1
EFI_LOADER_DATA         = 2
EFI_LOAD_ERROR          = 0x8000000000000001
EFI_HHDM_MAX_PA         = 0x00003ffffffff000
EFI_PL011_PA            = 0x09000000

// Single contiguous pre-EBS scratch allocation (< 64 TiB); raw EFI mmap is dynamically probed & allocated
SCRATCH_PT_PAGES        = 256
SCRATCH_PT_END_OFF      = SCRATCH_PT_PAGES * 4096
SCRATCH_KSTACK_TOP_OFF  = (SCRATCH_PT_PAGES + 4) * 4096
SCRATCH_BOOT_INFO_OFF   = (SCRATCH_PT_PAGES + 4) * 4096    // +0 boot_info, +256 gex_info, +384 pt_pool_desc, +1024 cmdline (3072 B)
SCRATCH_GEX_INFO_OFF    = SCRATCH_BOOT_INFO_OFF + 256
SCRATCH_PT_DESC_OFF     = SCRATCH_BOOT_INFO_OFF + 384
SCRATCH_CMDLINE_OFF     = SCRATCH_BOOT_INFO_OFF + 1024
SCRATCH_CMDLINE_MAX     = 3071
SCRATCH_MMAP_OFF        = (SCRATCH_PT_PAGES + 5) * 4096    // 24 KiB == 1024 * 24 B (gl.BOOT_MMAP_CAP)
SCRATCH_TOTAL_PAGES     = SCRATCH_PT_PAGES + 11            // 267 pages = 1068 KiB
EFI_MMAP_SLACK_BYTES    = 16384                            // +4 pages slack for allocation & EBS retries

region rdata, align=8
    guid_loaded_img: qword 0x11d295625b1b31a1, 0x3b7269c9a0003f8e
    guid_simple_fs:  qword 0x11d26459964e5b22, 0x3b7269c9a000398e
    guid_file_info:  qword 0x11d26d3f09576e92, 0x3b7269c9a000398e
    guid_gop:        qword 0x4a3823dc9042a9de, 0x6a5180d0de7afb96
    guid_acpi20:     qword 0x11d3e4f18868e871, 0x81883cc7800022bc
    guid_acpi10:     qword 0x11d32d88eb9d2d30, 0x4dc13f279000169a
    guid_fdt:        qword 0x41a5f19cb1b621d5, 0xe0aa692c15d90b83
    // EFI_MEMORY_TYPE (0..15) -> GroudonMemRegion.kind
    // 0:RES, 1-2:BOOT_RECLAIM, 3-4:USABLE, 5-6:RES(Runtime), 7:USABLE, 8:RES, 9:ACPI_RECLAIM, 10:ACPI_NVS, 11-12:MMIO, 13-15:RES
    efi_kind_tbl:    byte 2, 6, 6, 1, 1, 2, 2, 1, 2, 3, 4, 5, 5, 2, 2, 2
    wstr_kernel:     word '\\', 'g', 'r', 'o', 'u', 'd', 'o', 'n', '.', 'g', 'e', 'x', 0
    wstr_initrd:     word '\\', 'i', 'n', 'i', 't', 'r', 'd', '.', 'l', 'z', '4', 0
    wstr_cmdline:    word '\\', 'c', 'm', 'd', 'l', 'i', 'n', 'e', '.', 't', 'x', 't', 0
end

region text
    // SysV / AAPCS64 -> UEFI 5-arg call bridge: efi_call(arg0=fn, arg1=u0, arg2=u1, arg3=u2, arg4=u3, arg5=u4) -> ret0
    align 16
    efi_call:
    if_arch x86
        sub rsp, 40
        mov r11, rdi
        mov [rsp + 32], r9
        mov r9, r8
        mov r8, rcx
        mov rcx, rsi
        call r11
        add rsp, 40
        ret
    elseif_arch aarch64
        mov x9, x0
        mov x0, x1
        mov x1, x2
        mov x2, x3
        mov x3, x4
        mov x4, x5
        br x9
    end

    // guid_eq(arg0=g1, arg1=g2) -> ret0=1 if equal else 0
    align 4
    contract guid_eq
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg2, abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    guid_eq:
        do
            let g1 @ abi.arg0, g2 @ abi.arg1, lo1 @ abi.arg2, lo2 @ abi.arg3, r0 @ abi.ret0
            lo1 = mem64[g1]
            lo2 = mem64[g2]
            if lo1 ~= lo2 then
                r0 = 0
                ret
            end
            lo1 = mem64[g1 + 8]
            lo2 = mem64[g2 + 8]
            r0 = 0
            if lo1 == lo2 then
                r0 = 1
            end
            ret
        end

    // efi_alloc_pages(arg0=bs, arg1=pages) -> ret0=phys_addr (< 64 TiB) or 0 on failure
    align 4
    efi_alloc_pages:
        do
            let bs @ abi.arg0, pages @ abi.arg1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0
            frame save abi.lr, locals(pa: u64), align 16
                a3 := pages
                a0 = mem64[bs + EFI_BS_ALLOC_PAGES]
                movi @a1, EFI_HHDM_MAX_PA
                mem64[stack + frame.pa] = a1
                a1 = EFI_ALLOC_MAX_ADDR
                a2 = EFI_LOADER_DATA
                addr_stack @a4, frame.pa
                invoke efi_call
                if r0 ~= 0 then
                    r0 = 0
                else
                    r0 = mem64[stack + frame.pa]
                end
            end
            ret
        end

    // efi_read_file(arg0=bs, arg1=root, arg2=wname) -> (ret0=buf_pa [0 on err], ret1=file_size)
    align 4
    efi_read_file:
        do
            let in_bs @ abi.arg0, in_root @ abi.arg1, in_name @ abi.arg2
            let bs @ abi.s0, fptr @ abi.s1, fsize @ abi.s2, buf @ abi.s3, got @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fh: u64, sz: u64, finfo: u8[256]), align 16
                bs = in_bs
                fptr = 0
                mem64[stack + frame.fh] = fptr

                a0 = mem64[in_root + EFI_FILE_OPEN]
                a3 := in_name
                a1 := in_root
                addr_stack @a2, frame.fh
                a4 = 1
                a5 = 0
                invoke efi_call
                if r0 ~= 0 then
                    goto .fail
                end
                fptr = mem64[stack + frame.fh]

                a0 = 256
                mem64[stack + frame.sz] = a0
                a0 = mem64[fptr + EFI_FILE_GET_INFO]
                a1 := fptr
                addr @a2, guid_file_info
                addr_stack @a3, frame.sz
                addr_stack @a4, frame.finfo
                invoke efi_call
                if r0 ~= 0 then
                    goto .close_fail
                end
                fsize = mem64[stack + frame.finfo + 8]
                if fsize == 0 then
                    goto .close_fail
                end

                a0 := bs
                a1 = fsize
                a1 += typ.PAGE_OFFSET_MASK
                a1 >>= typ.PAGE_SHIFT
                invoke efi_alloc_pages
                if r0 == 0 then
                    goto .close_fail
                end
                buf := r0

                got = 0
                while got <u fsize do
                    a0 = fsize
                    a0 -= got
                    mem64[stack + frame.sz] = a0
                    a0 = mem64[fptr + EFI_FILE_READ]
                    a1 := fptr
                    addr_stack @a2, frame.sz
                    a3 = buf
                    a3 += got
                    invoke efi_call
                    if r0 ~= 0 then
                        goto .close_fail
                    end
                    a0 = mem64[stack + frame.sz]
                    if a0 == 0 then
                        goto .close_fail
                    end
                    got += a0
                end

                a0 = mem64[fptr + EFI_FILE_CLOSE]
                a1 := fptr
                invoke efi_call
                r0 := buf
                r1 := fsize
                goto .done
            .close_fail:
                a0 = mem64[fptr + EFI_FILE_CLOSE]
                a1 := fptr
                invoke efi_call
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // efi_translate_mmap(arg0=efi_buf, arg1=map_size, arg2=desc_size, arg3=out_arr) -> ret0=count
    align 4
    contract efi_translate_mmap
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 80
        stack_net 0
    end
    efi_translate_mmap:
        do
            let in_ebuf @ abi.arg0, in_msz @ abi.arg1, in_dsz @ abi.arg2, in_out @ abi.arg3
            let cur @ abi.s0, endp @ abi.s1, dsz @ abi.s2, out @ abi.s3, cnt @ abi.s4
            let kind @ abi.arg4, base_v @ abi.t0, len_v @ abi.t1, tmp @ abi.arg5, prev @ abi.arg1, r0 @ abi.ret0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                cur = in_ebuf
                endp = in_ebuf
                endp += in_msz
                dsz = in_dsz
                out = in_out
                cnt = 0
                while cur <u endp do
                    kind:32 = mem32[cur]
                    base_v = mem64[cur + 8]
                    len_v = mem64[cur + 24]
                    len_v <<= typ.PAGE_SHIFT
                    if len_v == 0 then
                        goto .next_d
                    end
                    tmp = mem64[cur + 32]
                    tmp >>= 63
                    if tmp ~= 0 then
                        kind = bi.MEM_REGION_RESERVED
                    elseif kind:32 >=u 16 then
                        kind = bi.MEM_REGION_RESERVED
                    else
                        addr @tmp, efi_kind_tbl
                        kind = mem8[tmp + kind]
                    end

                    if cnt ~= 0 then
                        prev = out
                        prev -= bi.GroudonMemRegion.SIZE
                        tmp:32 = mem32[prev + bi.GroudonMemRegion.kind]
                        if tmp:32 == kind:32 then
                            tmp = mem64[prev + bi.GroudonMemRegion.base]
                            r0 = mem64[prev + bi.GroudonMemRegion.len]
                            tmp += r0
                            if tmp == base_v then
                                len_v += r0
                                mem64[prev + bi.GroudonMemRegion.len] = len_v
                                goto .next_d
                            end
                        end
                    end
                    if cnt <u gl.BOOT_MMAP_CAP then
                        mem64[out + bi.GroudonMemRegion.base] = base_v
                        mem64[out + bi.GroudonMemRegion.len] = len_v
                        mem32[out + bi.GroudonMemRegion.kind] = kind:32
                        tmp = 0
                        mem32[out + bi.GroudonMemRegion.flags] = tmp:32
                        out += bi.GroudonMemRegion.SIZE
                        cnt += 1
                    end
                .next_d:
                    cur += dsz
                end
                r0 := cnt
            end
            ret
        end

    // uefi_main(arg0=image_handle, arg1=system_table, arg2=tramp_pa, arg3=out_handoff[6*u64]) -> ret0=0 or EFI_LOAD_ERROR
    align 4
    uefi_main:
        do
            let in_img @ abi.arg0, in_st @ abi.arg1, in_tramp @ abi.arg2, in_hout @ abi.arg3
            let bs @ abi.s0, scratch @ abi.s1, binfo @ abi.s2, kphys @ abi.s3, gex_buf @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(img: u64, st: u64, tramp: u64, hout: u64, out_ptr: u64, root: u64, ksize: u64, entry_va: u64, msz: u64, mkey: u64, dsz: u64, dver: u64, mcnt: u64, efi_mmap: u64, efi_mmap_cap: u64), align 16
                mem64[stack + frame.img] = in_img
                mem64[stack + frame.st] = in_st
                mem64[stack + frame.tramp] = in_tramp
                mem64[stack + frame.hout] = in_hout
                bs = mem64[in_st + EFI_ST_BOOT_SERVICES]

                // 1. Disable UEFI boot watchdog & allocate single 144-page <64TiB scratch block
                a0 = mem64[bs + EFI_BS_SET_WATCHDOG]
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                invoke efi_call

                a0 := bs
                a1 = SCRATCH_TOTAL_PAGES
                invoke efi_alloc_pages
                if r0 == 0 then
                    goto .err
                end
                scratch := r0
                movi @t0, SCRATCH_BOOT_INFO_OFF
                binfo = scratch
                binfo += t0
                a0 := binfo
                a1 = typ.PAGE_SIZE
                t0 = 0
                while a1 ~= 0 do
                    mem64[a0] = t0
                    a0 += 8
                    a1 -= 8
                end

                // Seed architecture defaults (strictly Boot-Services-only; never touch RuntimeServices)
                a0 = UEFI_IS_ARM64
                if a0 == 0 then
                    t0 = bi.BOOT_FLAG_UEFI
                    mem64[binfo + bi.GroudonBootInfo.flags] = t0
                    t0 = 0x3f8
                    mem64[binfo + bi.GroudonBootInfo.uart_addr] = t0
                    t0 = bi.UART_KIND_NS16550_PIO
                    mem32[binfo + bi.GroudonBootInfo.uart_kind] = t0:32
                else
                    t0 = bi.BOOT_FLAG_UEFI | bi.BOOT_FLAG_UART_MMIO | bi.BOOT_FLAG_PSCI_HVC
                    mem64[binfo + bi.GroudonBootInfo.flags] = t0
                    movi @t0, EFI_PL011_PA
                    mem64[binfo + bi.GroudonBootInfo.uart_addr] = t0
                    t0 = bi.UART_KIND_PL011
                    mem32[binfo + bi.GroudonBootInfo.uart_kind] = t0:32
                end

                // 2. Scan ConfigurationTable for ACPI 2.0 (preferred), ACPI 1.0 fallback, and FDT
                a5 = mem64[stack + frame.st]
                a4 = mem64[a5 + EFI_ST_NUM_TABLES]
                a5 = mem64[a5 + EFI_ST_CONFIG_TABLE]
                while a4 ~= 0 do
                    a0 := a5
                    addr @a1, guid_acpi20
                    invoke guid_eq
                    if r0 ~= 0 then
                        t0 = mem64[a5 + 16]
                        mem64[binfo + bi.GroudonBootInfo.rsdp_phys] = t0
                        t0 = mem64[binfo + bi.GroudonBootInfo.flags]
                        t0 |= bi.BOOT_FLAG_ACPI
                        mem64[binfo + bi.GroudonBootInfo.flags] = t0
                        goto .next_cfg
                    end
                    a0 := a5
                    addr @a1, guid_acpi10
                    invoke guid_eq
                    if r0 ~= 0 then
                        t0 = mem64[binfo + bi.GroudonBootInfo.rsdp_phys]
                        if t0 == 0 then
                            t0 = mem64[a5 + 16]
                            mem64[binfo + bi.GroudonBootInfo.rsdp_phys] = t0
                            t0 = mem64[binfo + bi.GroudonBootInfo.flags]
                            t0 |= bi.BOOT_FLAG_ACPI
                            mem64[binfo + bi.GroudonBootInfo.flags] = t0
                        end
                        goto .next_cfg
                    end
                    a0 := a5
                    addr @a1, guid_fdt
                    invoke guid_eq
                    if r0 ~= 0 then
                        t0 = mem64[a5 + 16]
                        if t0 ~= 0 then
                            t1:32 = mem32[t0]
                            movi @a2, 0xedfe0dd0
                            if t1:32 == a2:32 then
                                mem64[binfo + bi.GroudonBootInfo.dtb_phys] = t0
                                t1:32 = mem32[t0 + 4]
                                a2 = t1
                                a2 >>= 24
                                a3 = t1
                                a3 >>= 8
                                a3 &= 0xff00
                                a2 |= a3
                                a3 = t1
                                a3 <<= 8
                                a3 &= 0xff0000
                                a2 |= a3
                                t1 &= 0xff
                                t1 <<= 24
                                a2 |= t1
                                mem64[binfo + bi.GroudonBootInfo.dtb_size] = a2
                                t0 = mem64[binfo + bi.GroudonBootInfo.flags]
                                t0 |= bi.BOOT_FLAG_DTB
                                mem64[binfo + bi.GroudonBootInfo.flags] = t0
                            end
                        end
                    end
                .next_cfg:
                    a5 += 24
                    a4 -= 1
                end

                // 3. Enumerate ALL GOP handles (skips OVMF ConSplitter PixelBltOnly; finds linear QemuVideoDxe / Ramfb GOP)
                a0 = 0
                mem64[stack + frame.mcnt] = a0
                mem64[stack + frame.out_ptr] = a0
                a0 = mem64[bs + EFI_BS_LOCATE_HBUF]
                a1 = 2                                  // ByProtocol
                addr @a2, guid_gop
                a3 = 0
                addr_stack @a4, frame.mcnt
                addr_stack @a5, frame.out_ptr
                invoke efi_call
                if r0 ~= 0 then
                    goto .gop_done
                end
                a0 = mem64[stack + frame.out_ptr]
                mem64[stack + frame.msz] = a0           // handle_buf
                a0 = 0
                mem64[stack + frame.mkey] = a0          // idx = 0
                a1 = mem64[stack + frame.mcnt]
                while a0 <u a1 do
                    a1 = mem64[stack + frame.msz]
                    a1 = mem64[a1 + a0 * 8]             // handle_buf[idx]
                    a0 = mem64[bs + EFI_BS_HANDLE_PROTO]
                    addr @a2, guid_gop
                    addr_stack @a3, frame.out_ptr
                    invoke efi_call
                    if r0 == 0 then
                        a0 = mem64[stack + frame.out_ptr]
                        if a0 ~= 0 then
                            a1 = mem64[a0 + EFI_GOP_MODE]
                            if a1 ~= 0 then
                                a2 = mem64[a1 + 8]
                                a3 = mem64[a1 + 24]
                                a4 = mem64[a1 + 32]
                                if a2 ~= 0 then
                                    if a3 ~= 0 then
                                        if a4 ~= 0 then
                                            t0:32 = mem32[a2 + 12]
                                            a0 = 0
                                            if t0:32 == 0 then
                                                a0 = bi.FB_FMT_XBGR8888
                                            elseif t0:32 == 1 then
                                                a0 = bi.FB_FMT_XRGB8888
                                            elseif t0:32 == 2 then
                                                // PixelBitMask: accept standard 32-bpp XRGB8888 / XBGR8888 masks
                                                t1:32 = mem32[a2 + 20]
                                                movi @a1, 0x0000ff00
                                                if t1:32 == a1:32 then
                                                    t0:32 = mem32[a2 + 16]
                                                    a5:32 = mem32[a2 + 24]
                                                    movi @a1, 0x00ff0000
                                                    if t0:32 == a1:32 then
                                                        if a5:32 == 0x000000ff then
                                                            a0 = bi.FB_FMT_XRGB8888
                                                        end
                                                    elseif t0:32 == 0x000000ff then
                                                        if a5:32 == a1:32 then
                                                            a0 = bi.FB_FMT_XBGR8888
                                                        end
                                                    end
                                                end
                                            end
                                            if a0 ~= 0 then
                                                mem64[stack + frame.dver] = a0
                                                a5:32 = mem32[a2 + 4]
                                                t1:32 = mem32[a2 + 8]
                                                a1:32 = mem32[a2 + 32]
                                                if a5 ~= 0 then
                                                    if t1 ~= 0 then
                                                        if a1 >=u a5 then
                                                            a1 <<= 2
                                                            a0 = a1
                                                            a0 *= t1
                                                            if a0 <=u a4 then
                                                                mem64[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.phys] = a3
                                                                mem64[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.size] = a4
                                                                mem32[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.width] = a5:32
                                                                mem32[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.height] = t1:32
                                                                mem32[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.pitch] = a1:32
                                                                a0 = 32
                                                                mem16[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.bpp] = a0
                                                                a0 = mem64[stack + frame.dver]
                                                                mem16[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.format] = a0
                                                                t0 = mem64[binfo + bi.GroudonBootInfo.flags]
                                                                t0 |= bi.BOOT_FLAG_FB
                                                                mem64[binfo + bi.GroudonBootInfo.flags] = t0
                                                                goto .gop_done
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    a0 = mem64[stack + frame.mkey]
                    a0 += 1
                    mem64[stack + frame.mkey] = a0
                    a1 = mem64[stack + frame.mcnt]
                end
            .gop_done:

                // 4. Open ESP root volume via LoadedImage -> SimpleFileSystem -> OpenVolume
                a0 = mem64[bs + EFI_BS_HANDLE_PROTO]
                a1 = mem64[stack + frame.img]
                addr @a2, guid_loaded_img
                addr_stack @a3, frame.out_ptr
                invoke efi_call
                if r0 ~= 0 then
                    goto .err
                end
                a1 = mem64[stack + frame.out_ptr]
                a1 = mem64[a1 + EFI_LI_DEVICE_HANDLE]
                a0 = mem64[bs + EFI_BS_HANDLE_PROTO]
                addr @a2, guid_simple_fs
                addr_stack @a3, frame.out_ptr
                invoke efi_call
                if r0 ~= 0 then
                    goto .err
                end
                a1 = mem64[stack + frame.out_ptr]
                a0 = mem64[a1 + EFI_SFS_OPEN_VOLUME]
                addr_stack @a2, frame.root
                invoke efi_call
                if r0 ~= 0 then
                    goto .err
                end

                // 5. Read & validate \groudon.gex via std/gex.asm, allocate kphys, copy segments
                a0 := bs
                a1 = mem64[stack + frame.root]
                addr @a2, wstr_kernel
                invoke efi_read_file
                if r0 == 0 then
                    goto .err
                end
                gex_buf := r0
                a0 := gex_buf
                a1 := r1
                movi @a2, SCRATCH_GEX_INFO_OFF
                a2 += scratch
                invoke gl.gex_validate_kernel
                if r0 ~= 0 then
                    goto .err
                end
                movi @a0, SCRATCH_GEX_INFO_OFF
                a0 += scratch
                t0 = mem64[a0 + sgex.GexInfo.image_span]
                mem64[stack + frame.ksize] = t0
                t1 = mem64[a0 + sgex.GexInfo.image_base]
                a1 = mem64[a0 + sgex.GexInfo.entry_rva]
                t1 += a1
                mem64[stack + frame.entry_va] = t1

                a0 := bs
                a1 = t0
                a1 >>= typ.PAGE_SHIFT
                invoke efi_alloc_pages
                if r0 == 0 then
                    goto .err
                end
                kphys := r0
                a0 := gex_buf
                movi @a1, SCRATCH_GEX_INFO_OFF
                a1 += scratch
                a2 := kphys
                invoke gl.gex_copy_segments

                // Optional \initrd.lz4 & \cmdline.txt
                a0 := bs
                a1 = mem64[stack + frame.root]
                addr @a2, wstr_initrd
                invoke efi_read_file
                if r0 ~= 0 then
                    mem64[binfo + bi.GroudonBootInfo.initrd_phys] = r0
                    mem64[binfo + bi.GroudonBootInfo.initrd_size] = r1
                end
                a0 := bs
                a1 = mem64[stack + frame.root]
                addr @a2, wstr_cmdline
                invoke efi_read_file
                if r0 ~= 0 then
                    t1 := r1
                    if t1 >u SCRATCH_CMDLINE_MAX then
                        t1 = SCRATCH_CMDLINE_MAX
                    end
                    movi @a2, SCRATCH_CMDLINE_OFF
                    a2 += scratch
                    a3 = 0
                    while a3 <u t1 do
                        t0 = mem8[r0 + a3]
                        if t0 == 10 then
                            break
                        elseif t0 == 13 then
                            break
                        elseif t0 == 0 then
                            break
                        end
                        mem8[a2 + a3] = t0
                        a3 += 1
                    end
                    t0 = 0
                    mem8[a2 + a3] = t0
                    if a3 ~= 0 then
                        mem64[binfo + bi.GroudonBootInfo.cmdline_phys] = a2
                        mem64[binfo + bi.GroudonBootInfo.cmdline_len] = a3
                    end
                end
                a1 = mem64[stack + frame.root]
                a0 = mem64[a1 + EFI_FILE_CLOSE]
                invoke efi_call

                // 6. Probe required GetMemoryMap buffer size dynamically, allocate with slack, then EBS loop
                a0 = 0
                mem64[stack + frame.msz] = a0
                a0 = mem64[bs + EFI_BS_GET_MMAP]
                addr_stack @a1, frame.msz
                a2 = 0
                addr_stack @a3, frame.mkey
                addr_stack @a4, frame.dsz
                addr_stack @a5, frame.dver
                invoke efi_call
                a1 = mem64[stack + frame.msz]
                if a1 == 0 then
                    movi @a1, 32768
                end
                movi @t0, EFI_MMAP_SLACK_BYTES
                a1 += t0
                a1 += typ.PAGE_OFFSET_MASK
                a1 >>= typ.PAGE_SHIFT
                t1 := a1
                t1 <<= typ.PAGE_SHIFT
                mem64[stack + frame.efi_mmap_cap] = t1
                a0 := bs
                invoke efi_alloc_pages
                if r0 == 0 then
                    goto .err
                end
                mem64[stack + frame.efi_mmap] = r0

                // GetMemoryMap -> ExitBootServices retry loop (ZERO allocations/prints inside!)
                a5 = 8
                while a5 ~= 0 do
                    a5 -= 1
                    mem64[stack + frame.mcnt] = a5
                    a0 = mem64[stack + frame.efi_mmap_cap]
                    mem64[stack + frame.msz] = a0
                    a0 = mem64[bs + EFI_BS_GET_MMAP]
                    addr_stack @a1, frame.msz
                    a2 = mem64[stack + frame.efi_mmap]
                    addr_stack @a3, frame.mkey
                    addr_stack @a4, frame.dsz
                    addr_stack @a5, frame.dver
                    invoke efi_call
                    if r0 ~= 0 then
                        goto .err
                    end
                    a0 = mem64[bs + EFI_BS_EXIT_BS]
                    a1 = mem64[stack + frame.img]
                    a2 = mem64[stack + frame.mkey]
                    invoke efi_call
                    if r0 == 0 then
                        goto .ebs_ok
                    end
                    a5 = mem64[stack + frame.mcnt]
                end
                goto .err

            .ebs_ok:
                // ---- POST-ExitBootServices: ZERO UEFI calls permitted below! ----
                a0 = mem64[stack + frame.efi_mmap]
                a1 = mem64[stack + frame.msz]
                a2 = mem64[stack + frame.dsz]
                movi @a3, SCRATCH_MMAP_OFF
                a3 += scratch
                invoke efi_translate_mmap

                a1 := r0
                movi @a0, SCRATCH_MMAP_OFF
                a0 += scratch
                invoke gl.mmap_normalize
                mem64[stack + frame.mcnt] = r0

                a1 := r0
                movi @a0, SCRATCH_MMAP_OFF
                a0 += scratch
                a2 = gl.BOOT_MMAP_CAP
                a3 = 0
                a4 = typ.PAGE_SIZE
                a5 = bi.MEM_REGION_RESERVED
                invoke gl.mmap_carve
                mem64[stack + frame.mcnt] = r0

                a1 := r0
                movi @a0, SCRATCH_MMAP_OFF
                a0 += scratch
                a2 = gl.BOOT_MMAP_CAP
                a3 := kphys
                a4 = mem64[stack + frame.ksize]
                a5 = bi.MEM_REGION_KERNEL_IMAGE
                invoke gl.mmap_carve
                mem64[stack + frame.mcnt] = r0

                a4 = mem64[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.size]
                if a4 ~= 0 then
                    movi @a0, SCRATCH_MMAP_OFF
                    a0 += scratch
                    a1 = mem64[stack + frame.mcnt]
                    a2 = gl.BOOT_MMAP_CAP
                    a3 = mem64[binfo + bi.GroudonBootInfo.fb + bi.GroudonFramebuffer.phys]
                    a5 = bi.MEM_REGION_FRAMEBUFFER
                    invoke gl.mmap_carve
                    mem64[stack + frame.mcnt] = r0
                end
                a4 = mem64[binfo + bi.GroudonBootInfo.dtb_size]
                if a4 ~= 0 then
                    movi @a0, SCRATCH_MMAP_OFF
                    a0 += scratch
                    a1 = mem64[stack + frame.mcnt]
                    a2 = gl.BOOT_MMAP_CAP
                    a3 = mem64[binfo + bi.GroudonBootInfo.dtb_phys]
                    a5 = bi.MEM_REGION_BOOT_RECLAIM
                    invoke gl.mmap_carve
                    mem64[stack + frame.mcnt] = r0
                end

                // 7. Build RAM-only HHDM + W^X kernel + 1-page identity trampoline (+ arm64 PL011)
                movi @a0, SCRATCH_PT_DESC_OFF
                a0 += scratch
                mem64[a0 + bpt.PtPool.cur] = scratch
                movi @t0, SCRATCH_PT_END_OFF
                t0 += scratch
                mem64[a0 + bpt.PtPool.endp] = t0
                movi @a1, SCRATCH_MMAP_OFF
                a1 += scratch
                a2 = mem64[stack + frame.mcnt]
                a3 := gex_buf
                a4 := kphys
                a5 = mem64[stack + frame.tramp]
                invoke bpt.pt_build_boot_tables
                if r0 == 0 then
                    goto .err
                end
                mem64[stack + frame.msz] = r0
                mem64[stack + frame.mkey] = r1

                a0 = UEFI_IS_ARM64
                if a0 ~= 0 then
                    t0:32 = mem32[binfo + bi.GroudonBootInfo.uart_kind]
                    a3 = mem64[binfo + bi.GroudonBootInfo.uart_addr]
                    if t0:32 == bi.UART_KIND_PL011 then
                        if a3 ~= 0 then
                            movi @t0, typ.PAGE_MASK
                            a3 &= t0
                            movi @a0, SCRATCH_PT_DESC_OFF
                            a0 += scratch
                            a1 = mem64[stack + frame.msz]
                            movi @a2, typ.GROUDON_EARLY_UART_VA
                            a4 = typ.PAGE_SIZE
                            movi @a5, bpt.PT_DEV_LEAF
                            invoke bpt.pt_map_range
                            if r0 ~= 0 then
                                goto .err
                            end
                        end
                    end
                end

                // 8. Finalize GroudonBootInfo v1 & return handoff descriptors to arch entry
                a0 := binfo
                a1 := kphys
                a2 = mem64[stack + frame.ksize]
                movi @a3, SCRATCH_MMAP_OFF
                a3 += scratch
                a4 = mem64[stack + frame.mcnt]
                invoke bpt.boot_finalize_info

                a4 = mem64[stack + frame.hout]
                a0 = mem64[stack + frame.msz]
                mem64[a4 + 0] = a0
                movi @a1, typ.GROUDON_HHDM_BASE
                a1 += binfo
                mem64[a4 + 8] = a1
                movi @a2, SCRATCH_KSTACK_TOP_OFF
                a2 += scratch
                movi @t0, typ.GROUDON_HHDM_BASE
                a2 += t0
                mem64[a4 + 16] = a2
                a3 = mem64[stack + frame.entry_va]
                mem64[a4 + 24] = a3
                a0 = mem64[stack + frame.mkey]
                mem64[a4 + 32] = a0
                mem64[a4 + 40] = binfo
                r0 = 0
                goto .done

            .err:
                movi @r0, EFI_LOAD_ERROR
            .done:
            end
            ret
        end
end
