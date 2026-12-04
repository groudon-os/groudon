// boot/direct/x86_64_pvh.asm — Fast QEMU Q35 PVH direct-boot shim
// Embeds build/groudon-x64.elf via incbin, loads its W^X PT_LOAD segments,
// builds RAM-only HHDM + W^X kernel + 1-page identity trampoline, populates
// GroudonBootInfo v1, and enters higher-half kmain(rdi = hhdm + boot_pa).
// Spec: docs/spec/02-boot-and-platform.md §2.2

import "std/abi/elf64.asm" as elf
import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi
import "boot/common/elf_load.asm" as el

org 0x100000

XEN_ELFNOTE_PHYS32_ENTRY = 18
HVM_START_MAGIC          = 0x336ec578
BOOT_MMAP_CAP            = 128
PT_POOL_PAGES            = 128

// x86-64 PTE flags
PTE_P   = 1 << 0
PTE_W   = 1 << 1
PTE_PS  = 1 << 7
PTE_G   = 1 << 8
PTE_NX  = 1 << 63

// ---- Outer PVH ELF64 Header (1 PT_LOAD + 1 PT_NOTE) ----
ehdr:
    byte elf.ELF_MAG0, elf.ELF_MAG1, elf.ELF_MAG2, elf.ELF_MAG3
    byte elf.ELFCLASS64, elf.ELFDATA2LSB, elf.EV_CURRENT, elf.ELFOSABI_NONE
    fill 8, 0
    word elf.ET_EXEC
    word elf.EM_X86_64
    dword elf.EV_CURRENT
    qword pvh_entry32
    qword phdr - ehdr
    qword 0
    dword 0
    word elf.Elf64Ehdr.SIZE
    word elf.Elf64Phdr.SIZE
    word 2
    word 0, 0, 0

phdr:
    // PT_LOAD[0]: entire shim image at PA=VA=0x100000
    dword elf.PT_LOAD
    dword elf.PF_R | elf.PF_W | elf.PF_X
    qword 0
    qword ehdr
    qword ehdr
    qword pvh_file_end - ehdr
    qword pvh_mem_end - ehdr
    qword 0x1000

    // PT_NOTE: XEN_ELFNOTE_PHYS32_ENTRY = 18
    dword elf.PT_NOTE
    dword elf.PF_R
    qword pvh_note - ehdr
    qword pvh_note
    qword pvh_note
    qword pvh_note_end - pvh_note
    qword pvh_note_end - pvh_note
    qword 4

align 4
pvh_note:
    dword 4                                 // n_namesz ("Xen\0")
    dword 4                                 // n_descsz (u32 entry PA)
    dword XEN_ELFNOTE_PHYS32_ENTRY          // n_type = 18
    byte "Xen", 0
    dword pvh_entry32
pvh_note_end:

// ---- 32-bit Protected-Mode PVH Entry -> Temporary Long Mode ----
bits 32
align 16
pvh_entry32:
    cli
    cld
    mov esp, boot_stack_top
    mov esi, ebx                            // preserve hvm_start_info PA in esi

    // Zero temporary page tables (6 pages = 24 KiB: temp_pml4 + temp_pdpt + 4 PDs)
    mov edi, temp_pml4
    xor eax, eax
    mov ecx, 6144
    rep stosd

    // Link temp_pml4[0] -> temp_pdpt
    mov eax, temp_pdpt
    or eax, 3                               // P | W
    mov dword [temp_pml4], eax

    // Link temp_pdpt[0..3] -> temp_pd0..3 (identity map 0..4 GiB with 2 MiB pages)
    mov edi, temp_pdpt
    mov eax, temp_pd0
    or eax, 3
    mov ecx, 4
.link_pdpt:
    mov dword [edi], eax
    add eax, 4096
    add edi, 8
    dec ecx
    jnz .link_pdpt

    // Fill 2048 x 2 MiB identity PDEs (0..4 GiB)
    mov edi, temp_pd0
    xor eax, eax
    xor edx, edx
    mov ecx, 2048
.fill_pd:
    mov ebx, eax
    or ebx, 0x83                            // P | W | PS
    mov dword [edi], ebx
    mov dword [edi + 4], edx
    add eax, 0x200000
    adc edx, 0
    add edi, 8
    dec ecx
    jnz .fill_pd

    // Enable PAE (bit 5) + PGE (bit 7)
    mov eax, cr4
    or eax, 0xa0
    mov cr4, eax

    // Load temp_pml4 into CR3
    mov eax, temp_pml4
    mov cr3, eax

    // Program IA32_PAT (MSR 0x277): PAT0=WB(06), PAT1=WC(01), PAT2=UC(00)
    mov ecx, 0x277
    mov eax, 0x00000106
    mov edx, 0x00000106
    wrmsr

    // Enable IA32_EFER.LME (bit 8) | IA32_EFER.NXE (bit 11)
    mov ecx, 0xc0000080
    rdmsr
    or eax, 0x900
    wrmsr

    // Enable CR0.PE (bit 0) | CR0.WP (bit 16) | CR0.PG (bit 31)
    mov eax, cr0
    or eax, 0x80010001
    mov cr0, eax

    lgdt [gdt64_desc]
    jmp 0x08:pvh_entry64

// ---- 64-bit Portable PVH Loader ----
bits 64
align 16
pvh_entry64:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    xor eax, eax
    mov fs, ax
    mov gs, ax

    mov rsp, boot_stack_top
    mov edi, esi                            // zero-extend 32-bit hvm_start_info PA -> rdi
    call pvh_main64

    // Should never return; fail cleanly via isa-debug-exit
.hang:
    mov al, typ.KTEST_EXIT_FAIL
    mov dx, 0xf4
    out dx, al
    cli
    hlt
    jmp .hang

// Emit shared portable ELF64 loader + mmap normalizer
emit el.text

// ---- PT bump allocator: alloc_pt_page() -> ret0=zeroed 4 KiB PA (or 0) ----
align 16
alloc_pt_page:
    do
        let ptr @ abi.arg0, cur @ abi.arg1, endp @ abi.arg2, p @ abi.ret0, z @ abi.t0
        addr.near @ptr, pt_pool_cursor
        cur = mem64[ptr]
        addr.near @endp, pt_pool_end
        if cur >=u endp then
            p = 0
            ret
        end
        p := cur
        z = typ.PAGE_SIZE
        cur += z
        mem64[ptr] = cur
        // Zero 4 KiB page
        endp = p
        endp += z
        z = 0
        cur = p
        while cur <u endp do
            mem64[cur] = z
            cur += 8
        end
        ret
    end

// ---- map_page_4k(arg0=pml4_pa, arg1=va, arg2=pa, arg3=pte_flags) ----
align 16
map_page_4k:
    do
        let in_pml4 @ abi.arg0, in_va @ abi.arg1, in_pa @ abi.arg2, in_flg @ abi.arg3
        let tbl @ abi.s0, va @ abi.s1, pa @ abi.s2, flg @ abi.s3, lvl @ abi.s4
        let idx @ abi.arg0, ent @ abi.arg1, shift @ abi.arg2, r0 @ abi.ret0, mask @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            tbl = in_pml4
            va = in_va
            pa = in_pa
            flg = in_flg

            // Walk L4 (shift 39), L3 (shift 30), L2 (shift 21)
            lvl = 3
            while lvl ~= 0 do
                idx = va
                if lvl == 3 then
                    idx >>= 39
                elseif lvl == 2 then
                    idx >>= 30
                else
                    idx >>= 21
                end
                idx &= 0x1ff
                ent = mem64[tbl + idx * 8]
                mask = ent
                mask &= PTE_P
                if mask == 0 then
                    invoke alloc_pt_page
                    if r0 == 0 then
                        goto .done
                    end
                    ent = r0
                    ent |= 3                // P | W (intermediate table)
                    // Recompute idx after call
                    idx = va
                    if lvl == 3 then
                        idx >>= 39
                    elseif lvl == 2 then
                        idx >>= 30
                    else
                        idx >>= 21
                    end
                    idx &= 0x1ff
                    mem64[tbl + idx * 8] = ent
                end
                movi @mask, 0x000ffffffffff000
                tbl = ent
                tbl &= mask
                lvl -= 1
            end

            // Install L1 4 KiB leaf
            idx = va
            idx >>= 12
            idx &= 0x1ff
            ent = pa
            movi @mask, 0x000ffffffffff000
            ent &= mask
            ent |= flg
            mem64[tbl + idx * 8] = ent
        .done:
        end
        ret
    end

// ---- map_range_smart(arg0=pml4_pa, arg1=va, arg2=pa, arg3=len, arg4=pte_flags) ----
// Uses 2 MiB leaves when va, pa, and remaining len are 2 MiB aligned; otherwise 4 KiB leaves.
align 16
map_range_smart:
    do
        let in_pml4 @ abi.arg0, in_va @ abi.arg1, in_pa @ abi.arg2, in_len @ abi.arg3, in_flg @ abi.arg4
        let pml4 @ abi.s0, va @ abi.s1, pa @ abi.s2, rem @ abi.s3, flg @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let tmp @ abi.arg4, tbl @ abi.arg5, r0 @ abi.ret0, mask @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            pml4 = in_pml4
            va = in_va
            pa = in_pa
            rem = in_len
            flg = in_flg

            while rem ~= 0 do
                // Check 2 MiB alignment and rem >= 2 MiB
                movi @mask, 0x1fffff
                tmp = va
                tmp |= pa
                tmp &= mask
                if tmp == 0 then
                    movi @mask, 0x200000
                    if rem >=u mask then
                        // Map single 2 MiB leaf at L2
                        tbl = pml4
                        // L4 -> L3
                        a0 = va
                        a0 >>= 39
                        a0 &= 0x1ff
                        a1 = mem64[tbl + a0 * 8]
                        tmp = a1
                        tmp &= PTE_P
                        if tmp == 0 then
                            invoke alloc_pt_page
                            if r0 == 0 then
                                goto .done
                            end
                            a1 = r0
                            a1 |= 3
                            a0 = va
                            a0 >>= 39
                            a0 &= 0x1ff
                            mem64[pml4 + a0 * 8] = a1
                        end
                        movi @mask, 0x000ffffffffff000
                        tbl = a1
                        tbl &= mask

                        // L3 -> L2
                        a0 = va
                        a0 >>= 30
                        a0 &= 0x1ff
                        a1 = mem64[tbl + a0 * 8]
                        tmp = a1
                        tmp &= PTE_P
                        if tmp == 0 then
                            // Save tbl in a2 across alloc_pt_page? Use stack or recompute from pml4
                            invoke alloc_pt_page
                            if r0 == 0 then
                                goto .done
                            end
                            a1 = r0
                            a1 |= 3
                            // Re-fetch L3 from pml4
                            a0 = va
                            a0 >>= 39
                            a0 &= 0x1ff
                            tbl = mem64[pml4 + a0 * 8]
                            movi @mask, 0x000ffffffffff000
                            tbl &= mask
                            a0 = va
                            a0 >>= 30
                            a0 &= 0x1ff
                            mem64[tbl + a0 * 8] = a1
                        end
                        movi @mask, 0x000ffffffffff000
                        tbl = a1
                        tbl &= mask

                        // Install 2 MiB L2 leaf (only if L2 entry is currently absent)
                        a0 = va
                        a0 >>= 21
                        a0 &= 0x1ff
                        a1 = mem64[tbl + a0 * 8]
                        tmp = a1
                        tmp &= PTE_P
                        if tmp == 0 then
                            a1 = pa
                            a1 |= flg
                            a1 |= PTE_PS
                            mem64[tbl + a0 * 8] = a1
                            movi @mask, 0x200000
                            va += mask
                            pa += mask
                            rem -= mask
                            continue
                        end
                    end
                end

                // Fallback: 4 KiB page
                a0 := pml4
                a1 := va
                a2 := pa
                a3 := flg
                invoke map_page_4k
                mask = typ.PAGE_SIZE
                va += mask
                pa += mask
                if rem <=u mask then
                    rem = 0
                else
                    rem -= mask
                end
            end
        .done:
        end
        ret
    end

// ---- Main 64-bit PVH loader routine ----
align 16
pvh_main64:
    do
        let in_hvm @ abi.arg0
        let hvm @ abi.s0, cnt @ abi.s1, kphys @ abi.s2, pml4 @ abi.s3, hhdm @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ksize: u64, entry_va: u64), align 16
            hvm = in_hvm
            movi @hhdm, typ.GROUDON_HHDM_BASE

            // Initialize PT bump cursor
            addr.near @a0, pt_pool
            addr.near @a1, pt_pool_cursor
            mem64[a1] = a0

            // Validate hvm_start_info magic == 0x336ec578 and version >= 1
            a0:32 = mem32[hvm]
            movi @a1, HVM_START_MAGIC
            if a0:32 ~= a1:32 then
                goto .fail
            end
            a0:32 = mem32[hvm + 4]          // version
            if a0:32 == 0 then
                goto .fail
            end
            a2 = mem64[hvm + 40]            // memmap_paddr
            a3:32 = mem32[hvm + 48]         // memmap_entries
            if a2 == 0 then
                goto .fail
            end
            if a3:32 == 0 then
                goto .fail
            end
            if a3:32 >u BOOT_MMAP_CAP then
                a3 = BOOT_MMAP_CAP
            end

            // Convert PVH memmap entries -> GroudonMemRegion[]
            addr.near @a4, boot_mmap
            cnt = 0
            while a3 ~= 0 do
                t0 = mem64[a2]              // addr
                t1 = mem64[a2 + 8]          // size
                a0:32 = mem32[a2 + 16]      // e820 type
                a1 = bi.MEM_REGION_RESERVED
                if a0:32 == 1 then
                    a1 = bi.MEM_REGION_USABLE
                elseif a0:32 == 3 then
                    a1 = bi.MEM_REGION_ACPI_RECLAIM
                elseif a0:32 == 4 then
                    a1 = bi.MEM_REGION_ACPI_NVS
                end
                mem64[a4 + bi.GroudonMemRegion.base] = t0
                mem64[a4 + bi.GroudonMemRegion.len] = t1
                mem32[a4 + bi.GroudonMemRegion.kind] = a1:32
                a1 = 0
                mem32[a4 + bi.GroudonMemRegion.flags] = a1:32
                a2 += 24
                a4 += bi.GroudonMemRegion.SIZE
                cnt += 1
                a3 -= 1
            end

            // Normalize raw firmware map
            addr.near @a0, boot_mmap
            a1 := cnt
            invoke el.mmap_normalize
            cnt := r0

            // Inspect embedded groudon-x64.elf
            addr.near @a0, embedded_kernel_elf
            movi @a1, embedded_kernel_elf_end - embedded_kernel_elf
            a2 = elf.EM_X86_64
            addr.near @a3, elf_plan
            invoke el.elf_inspect
            if r0 ~= 0 then
                goto .fail
            end

            addr.near @a0, elf_plan
            a1 = mem64[a0 + el.ElfLoadPlan.kernel_size]
            mem64[stack + frame.ksize] = a1
            a1 = mem64[a0 + el.ElfLoadPlan.entry_va]
            mem64[stack + frame.entry_va] = a1

            // Carve [0, 0x1000) -> RESERVED (never allocate PA 0)
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            a3 = 0
            a4 = typ.PAGE_SIZE
            a5 = bi.MEM_REGION_RESERVED
            invoke el.mmap_carve
            cnt := r0

            // Carve entire shim image + BSS [ehdr, pvh_mem_end_aligned) -> BOOT_RECLAIM
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            addr.near @a3, ehdr
            addr.near @a4, pvh_mem_end
            a4 -= a3
            a4 += typ.PAGE_OFFSET_MASK
            movi @t0, typ.PAGE_MASK
            a4 &= t0
            a5 = bi.MEM_REGION_BOOT_RECLAIM
            invoke el.mmap_carve
            cnt := r0

            // Carve initrd module[0] if present -> BOOT_RECLAIM
            a0:32 = mem32[hvm + 12]         // nr_modules
            if a0:32 ~= 0 then
                a1 = mem64[hvm + 16]        // modlist_paddr
                if a1 ~= 0 then
                    t0 = mem64[a1]          // mod[0].paddr
                    t1 = mem64[a1 + 8]      // mod[0].size
                    if t1 ~= 0 then
                        addr.near @a0, boot_info
                        mem64[a0 + bi.GroudonBootInfo.initrd_phys] = t0
                        mem64[a0 + bi.GroudonBootInfo.initrd_size] = t1
                        // Page-align span outward for carving
                        a3 = t0
                        movi @a5, typ.PAGE_MASK
                        a3 &= a5
                        a4 = t0
                        a4 += t1
                        a4 += typ.PAGE_OFFSET_MASK
                        a4 &= a5
                        a4 -= a3
                        addr.near @a0, boot_mmap
                        a1 := cnt
                        a2 = BOOT_MMAP_CAP
                        a5 = bi.MEM_REGION_BOOT_RECLAIM
                        invoke el.mmap_carve
                        cnt := r0
                    end
                end
            end

            // Copy cmdline (bounded to 512 bytes) into boot_cmdline (already in BOOT_RECLAIM)
            a0 = mem64[hvm + 24]            // cmdline_paddr
            if a0 ~= 0 then
                addr.near @a1, boot_cmdline
                a2 = 0
                while a2 <u 511 do
                    t0 = mem8[a0 + a2]
                    mem8[a1 + a2] = t0
                    if t0:32 == 0 then
                        break
                    end
                    a2 += 1
                end
                t0 = 0
                mem8[a1 + a2] = t0
                if a2 ~= 0 then
                    addr.near @a3, boot_info
                    mem64[a3 + bi.GroudonBootInfo.cmdline_phys] = a1
                    mem64[a3 + bi.GroudonBootInfo.cmdline_len] = a2
                end
            end

            // Allocate contiguous physical span for kernel strictly above shim
            addr.near @a0, boot_mmap
            a1 := cnt
            addr.near @a2, pvh_mem_end
            a2 += typ.PAGE_OFFSET_MASK
            movi @t0, typ.PAGE_MASK
            a2 &= t0
            a3 = mem64[stack + frame.ksize]
            invoke el.mmap_find_usable
            if r0 == 0 then
                goto .fail
            end
            kphys := r0

            // Load W^X ELF64 PT_LOAD segments + zero .bss
            addr.near @a0, embedded_kernel_elf
            addr.near @a1, elf_plan
            a2 := kphys
            invoke el.elf_load_segments

            // Carve [kphys, ksize) -> KERNEL_IMAGE
            addr.near @a0, boot_mmap
            a1 := cnt
            a2 = BOOT_MMAP_CAP
            a3 := kphys
            a4 = mem64[stack + frame.ksize]
            a5 = bi.MEM_REGION_KERNEL_IMAGE
            invoke el.mmap_carve
            cnt := r0

            // Allocate final PML4
            invoke alloc_pt_page
            if r0 == 0 then
                goto .fail
            end
            pml4 := r0

            // Map RAM-only HHDM for USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6) as RW+NX+G
            // (KERNEL_IMAGE mapped per-segment below so RX/RO kernel pages get RO+NX HHDM aliases)
            a0 := pml4
            addr.near @a1, boot_mmap
            a2 := cnt
            invoke map_hhdm_regions

            // Map Higher-Half Kernel W^X segments AND matching W^X-safe HHDM aliases
            a0 := pml4
            addr.near @a1, elf_plan
            a2 := kphys
            invoke map_kernel_segments

            // Map ONLY the 1-page identity handoff trampoline (RX: P only, no W, no NX)
            a0 := pml4
            addr.near @a1, handoff_trampoline_page
            a2 := a1
            a3 = PTE_P
            invoke map_page_4k

            // Populate GroudonBootInfo v1 (192 bytes)
            addr.near @a0, boot_info
            movi @t0, bi.GROUDON_BOOT_MAGIC
            mem64[a0 + bi.GroudonBootInfo.magic] = t0
            t0 = bi.GROUDON_BOOT_VERSION
            mem32[a0 + bi.GroudonBootInfo.version] = t0:32
            t0 = bi.GroudonBootInfo.SIZE
            mem32[a0 + bi.GroudonBootInfo.size] = t0:32
            t0 = 0
            a1 = mem64[hvm + 32]            // rsdp_paddr
            if a1 ~= 0 then
                t0 = bi.BOOT_FLAG_ACPI
            end
            mem64[a0 + bi.GroudonBootInfo.flags] = t0
            mem64[a0 + bi.GroudonBootInfo.hhdm_base] = hhdm
            mem64[a0 + bi.GroudonBootInfo.kernel_phys_base] = kphys
            movi @t0, typ.GROUDON_KERNEL_VBASE
            mem64[a0 + bi.GroudonBootInfo.kernel_virt_base] = t0
            t0 = mem64[stack + frame.ksize]
            mem64[a0 + bi.GroudonBootInfo.kernel_size] = t0
            addr.near @t0, boot_mmap
            mem64[a0 + bi.GroudonBootInfo.mmap_phys] = t0
            mem32[a0 + bi.GroudonBootInfo.mmap_count] = cnt:32
            t0 = bi.GroudonMemRegion.SIZE
            mem32[a0 + bi.GroudonBootInfo.mmap_entry_size] = t0:32
            mem64[a0 + bi.GroudonBootInfo.rsdp_phys] = a1
            t0 = 0x3f8
            mem64[a0 + bi.GroudonBootInfo.uart_addr] = t0
            t0 = bi.UART_KIND_NS16550_PIO
            mem32[a0 + bi.GroudonBootInfo.uart_kind] = t0:32

            // Optional M0 negative-test fault injection (compile-time gated; 0 in normal builds)
            a1 = a0
            a1 += hhdm
            a0 := a1
            invoke maybe_inject_fault
            a1 := r0

            addr.near @a2, high_kstack_top
            a2 += hhdm
            a3 = mem64[stack + frame.entry_va]

            // Jump into the 1-page identity trampoline:
            // arg0=pml4, arg1=boot_va, arg2=high_rsp, arg3=entry_va
            a0 := pml4
            if_arch x86
                mov rdi, @a0
                mov rsi, @a1
                mov rdx, @a2
                mov rcx, @a3
                jmp handoff_trampoline
            elseif_arch aarch64
            end

        .fail:
        end
        ret
    end

// ---- Optional compile-time fault injection hook (0 = no-op) ----
align 16
maybe_inject_fault:
if_const BOOT_INJECT_FAULT == 1
    do
        let bva @ abi.arg0, r0 @ abi.ret0, p @ abi.arg1, t0 @ abi.t0
        addr.near @p, boot_info
        movi @t0, 0xdeadbeef
        mem64[p + bi.GroudonBootInfo.magic] = t0
        r0 := bva
        ret
    end
elseif_const BOOT_INJECT_FAULT == 2
    do
        let bva @ abi.arg0, r0 @ abi.ret0, p @ abi.arg1, t0 @ abi.t0
        addr.near @p, boot_info
        t0 = 99
        mem32[p + bi.GroudonBootInfo.version] = t0:32
        r0 := bva
        ret
    end
elseif_const BOOT_INJECT_FAULT == 3
    do
        let bva @ abi.arg0, r0 @ abi.ret0, p @ abi.arg1, t0 @ abi.t0
        addr.near @p, boot_mmap
        t0 = mem64[p + bi.GroudonMemRegion.base]
        mem64[p + bi.GroudonMemRegion.SIZE + bi.GroudonMemRegion.base] = t0
        r0 := bva
        ret
    end
elseif_const BOOT_INJECT_FAULT == 4
    do
        let bva @ abi.arg0, r0 @ abi.ret0, p @ abi.arg1, t0 @ abi.t0
        addr.near @p, boot_mmap
        movi @t0, typ.GROUDON_HHDM_LIMIT
        mem64[p + bi.GroudonMemRegion.base] = t0
        t0 = typ.PAGE_SIZE
        mem64[p + bi.GroudonMemRegion.len] = t0
        t0 = bi.MEM_REGION_USABLE
        mem32[p + bi.GroudonMemRegion.kind] = t0:32
        r0 := bva
        ret
    end
elseif_const BOOT_INJECT_FAULT == 5
    do
        let bva @ abi.arg0, r0 @ abi.ret0, p @ abi.arg1, t0 @ abi.t0
        addr.near @p, boot_info
        t0 = 0
        mem64[p + bi.GroudonBootInfo.rsdp_phys] = t0
        r0 := bva
        ret
    end
elseif_const BOOT_INJECT_FAULT == 6
    do
        let r0 @ abi.ret0
        r0 = 0x1000
        ret
    end
else
    do
        let bva @ abi.arg0, r0 @ abi.ret0
        r0 := bva
        ret
    end
end

// ---- map_hhdm_regions(arg0=pml4, arg1=mmap_ptr, arg2=cnt) ----
align 16
map_hhdm_regions:
    do
        let in_pml4 @ abi.arg0, in_mmap @ abi.arg1, in_cnt @ abi.arg2
        let pml4 @ abi.s0, cur @ abi.s1, rem @ abi.s2, hhdm @ abi.s3, rw_nx @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let k @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            pml4 = in_pml4
            cur = in_mmap
            rem = in_cnt
            movi @hhdm, typ.GROUDON_HHDM_BASE
            movi @rw_nx, PTE_P | PTE_W | PTE_G | PTE_NX

            while rem ~= 0 do
                k:32 = mem32[cur + bi.GroudonMemRegion.kind]
                // Map USABLE(1), ACPI_RECLAIM(3), BOOT_RECLAIM(6) strictly (never MMIO/RESERVED/NVS/FB)
                if k:32 == bi.MEM_REGION_USABLE then
                    goto .do_map
                elseif k:32 == bi.MEM_REGION_ACPI_RECLAIM then
                    goto .do_map
                elseif k:32 == bi.MEM_REGION_BOOT_RECLAIM then
                    goto .do_map
                end
                goto .next
            .do_map:
                a0 := pml4
                a2 = mem64[cur + bi.GroudonMemRegion.base]
                a3 = mem64[cur + bi.GroudonMemRegion.len]
                // Page-align outward for ACPI_RECLAIM/BOOT_RECLAIM sub-page spans
                a1 = a2
                movi @k, typ.PAGE_MASK
                a2 &= k
                a3 += a1
                a3 += typ.PAGE_OFFSET_MASK
                a3 &= k
                a3 -= a2
                a1 = a2
                a1 += hhdm
                a4 := rw_nx
                invoke map_range_smart
            .next:
                cur += bi.GroudonMemRegion.SIZE
                rem -= 1
            end
        end
        ret
    end

// ---- map_kernel_segments(arg0=pml4, arg1=plan_ptr, arg2=kphys) ----
// Maps each PT_LOAD with strict W^X at higher-half VA AND matching W^X-safe HHDM alias (RO+NX for RX/RO segs)
align 16
map_kernel_segments:
    do
        let in_pml4 @ abi.arg0, in_plan @ abi.arg1, in_kphys @ abi.arg2
        let pml4 @ abi.s0, seg @ abi.s1, rem @ abi.s2, kphys @ abi.s3, kbase @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let flg @ abi.t0, hflg @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(seg_pa: u64, seg_len: u64, hhdm_flg: u64), align 16
            pml4 = in_pml4
            kphys = in_kphys
            movi @kbase, typ.GROUDON_KERNEL_VBASE
            rem:32 = mem32[in_plan + el.ElfLoadPlan.seg_count]
            seg = in_plan
            seg += el.ElfLoadPlan.segs

            while rem ~= 0 do
                a1 = mem64[seg + el.ElfSegPlan.vaddr]
                a2 = a1
                a2 -= kbase
                a2 += kphys
                a3 = mem64[seg + el.ElfSegPlan.memsz]
                a3 += typ.PAGE_OFFSET_MASK
                movi @flg, typ.PAGE_MASK
                a3 &= flg
                mem64[stack + frame.seg_pa] = a2
                mem64[stack + frame.seg_len] = a3

                // Decode ELF PF_R/PF_W/PF_X -> strict W^X PTE flags
                flg:32 = mem32[seg + el.ElfSegPlan.flags]
                if flg:32 == 5 then                 // PF_R | PF_X (.text)
                    movi @a4, PTE_P | PTE_G
                    movi @hflg, PTE_P | PTE_G | PTE_NX
                elseif flg:32 == 6 then             // PF_R | PF_W (.data + .bss)
                    movi @a4, PTE_P | PTE_W | PTE_G | PTE_NX
                    movi @hflg, PTE_P | PTE_W | PTE_G | PTE_NX
                else                                // PF_R (.rodata)
                    movi @a4, PTE_P | PTE_G | PTE_NX
                    movi @hflg, PTE_P | PTE_G | PTE_NX
                end
                mem64[stack + frame.hhdm_flg] = hflg

                // 1. Higher-half kernel mapping
                a0 := pml4
                invoke map_range_smart

                // 2. W^X-safe HHDM alias for KERNEL_IMAGE pages
                a0 := pml4
                a2 = mem64[stack + frame.seg_pa]
                movi @a1, typ.GROUDON_HHDM_BASE
                a1 += a2
                a3 = mem64[stack + frame.seg_len]
                a4 = mem64[stack + frame.hhdm_flg]
                invoke map_range_smart

                seg += el.ElfSegPlan.SIZE
                rem -= 1
            end
        end
        ret
    end

// ---- Single 4 KiB Identity-Mapped Handoff Trampoline + GDT Page ----
align 4096
handoff_trampoline_page:
    // rdi = final_pml4, rsi = boot_va (HHDM), rdx = high_kstack_top (16B aligned), rcx = kmain entry_va
handoff_trampoline:
    mov cr3, rdi
    mov rsp, rdx
    mov rdi, rsi
    call rcx                                // guarantees rsp % 16 == 8 at kmain entry
.trap:
    cli
    hlt
    jmp .trap

align 16
gdt64:
    qword 0x0000000000000000                // 0x00: null
    qword 0x00af9b000000ffff                // 0x08: 64-bit code (L=1, D=0, P=1, A=1)
    qword 0x00cf93000000ffff                // 0x10: data (W=1, P=1, A=1)
gdt64_end:
gdt64_desc:
    word (gdt64_end - gdt64) - 1
    qword gdt64

assert ($ - handoff_trampoline_page) <= 4096

// ---- Embedded Byte-Identical Kernel ELF64 Image ----
align 4096
embedded_kernel_elf:
    incbin "groudon-x64.elf"
embedded_kernel_elf_end:

pvh_file_end:

// ---- Trailing nobits Scratch / Boot Page Tables / Stacks (0 file bytes) ----
region pvh_bss, nobits, align=4096
    temp_pml4:      reserve u8[4096]
    temp_pdpt:      reserve u8[4096]
    temp_pd0:       reserve u8[4096]
    temp_pd1:       reserve u8[4096]
    temp_pd2:       reserve u8[4096]
    temp_pd3:       reserve u8[4096]
    pt_pool:        reserve u8[PT_POOL_PAGES * 4096]
    pt_pool_end:    reserve u8[0]
    boot_stack:     reserve u8[16384]
    boot_stack_top: reserve u8[0]
    high_kstack:    reserve u8[16384]
    high_kstack_top: reserve u8[0]
    pt_pool_cursor: reserve u64
    boot_info:      reserve u8[192]
    elf_plan:       reserve u8[184]
    boot_mmap:      reserve u8[BOOT_MMAP_CAP * 24]
    boot_cmdline:   reserve u8[512]
    pvh_mem_end:    reserve u8[0]
end
emit pvh_bss
