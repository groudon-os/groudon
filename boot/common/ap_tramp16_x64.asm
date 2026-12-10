// boot/common/ap_tramp16_x64.asm — x86_64 16-bit Real -> 32-bit Protected -> 64-bit Long Mode AP Trampoline
// Copied by BSP to PA 0x8000 (SIPI vector 0x08). Reads ApBootInfo at PA 0x8200 (zero writes to RO+X page!).
// Pre-sets GDT Accessed bits (0x9B/0x93) so hardware never writes to the RO+X identity page during segment loads.

org 0x8000

AP_MBOX = 0x8200

bits 16
ap_tramp16_start:
    cli
    cld
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    lgdt [ap_gdtr]
    mov eax, cr0
    or eax, 1
    mov cr0, eax
    jmp 0x08:ap_pm32

bits 32
align 8
ap_pm32:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov fs, ax
    mov gs, ax
    mov eax, cr4
    or eax, (1 << 5)                        // CR4.PAE = 1
    mov cr4, eax
    mov eax, dword [AP_MBOX + 0x10]         // ApBootInfo.root_hi_pa (low 32-bit bootstrap CR3)
    mov cr3, eax
    mov ecx, 0x277                          // IA32_PAT: PAT0=WB(06), PAT1=WC(01), PAT2=UC(00)
    mov eax, 0x00000106
    mov edx, 0x00000106
    wrmsr
    mov ecx, 0xc0000080                     // IA32_EFER
    rdmsr
    or eax, 0x00000900                      // LME (bit 8) | NXE (bit 11)
    wrmsr
    mov eax, cr0
    and eax, 0x9fffffff                     // Clear CR0.CD (bit 30) & CR0.NW (bit 29)
    or eax, 0x80010000                      // PG (bit 31) | WP (bit 16)
    mov cr0, eax
    jmp 0x18:ap_lm64

bits 64
align 8
ap_lm64:
    mov ax, 0x20
    mov ds, ax
    mov es, ax
    mov ss, ax
    xor eax, eax
    mov fs, ax
    mov gs, ax
    mov rax, qword [AP_MBOX + 0x10]         // Reload full 64-bit ApBootInfo.root_hi_pa
    mov cr3, rax
    mov rax, cr4
    or rax, (1 << 7)                        // Enable CR4.PGE = 1 after full CR3 load
    mov cr4, rax
    mov rdi, qword [AP_MBOX + 0x00]         // arg0 = cpu_id
    mov rsp, qword [AP_MBOX + 0x20]         // VM_GUARD_BOTH AP kernel stack top (16B aligned)
    mov rax, qword [AP_MBOX + 0x30]         // higher-half entry_va
    jmp rax

align 8
ap_gdt:
    qword 0x0000000000000000                // 0x00: null
    qword 0x00cf9b000000ffff                // 0x08: 32-bit code (Accessed=1)
    qword 0x00cf93000000ffff                // 0x10: 32-bit data (Accessed=1)
    qword 0x00af9b000000ffff                // 0x18: 64-bit code (Accessed=1)
    qword 0x00cf93000000ffff                // 0x20: 64-bit data (Accessed=1)
ap_gdt_end:

ap_gdtr:
    word ap_gdt_end - ap_gdt - 1
    dword ap_gdt

assert ($ - ap_tramp16_start) <= 0x200
