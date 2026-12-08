// src/l1_hal/serial.asm — L1 HAL: early debug UART (NS16550 PIO/MMIO + PL011)
// Spec: docs/spec/02-boot-and-platform.md §4

import "l0/types.asm" as typ
import "l0/boot_info.asm" as bi

if_arch x86
    bits 64
end

COM1_DEFAULT_PORT = 0x3f8
PL011_DR_OFF      = 0x00
PL011_FR_OFF      = 0x18
PL011_FR_BUSY     = 0x08
PL011_FR_RXFE     = 0x10
PL011_FR_TXFF     = 0x20
NS16550_LSR_OFF   = 0x05
NS16550_LSR_DR    = 0x01
NS16550_LSR_THRE  = 0x20
NS16550_LSR_TEMT  = 0x40

if_arch x86
    DEFAULT_UART_KIND = bi.UART_KIND_NS16550_PIO
    DEFAULT_UART_ADDR = COM1_DEFAULT_PORT
elseif_arch aarch64
    DEFAULT_UART_KIND = bi.UART_KIND_PL011
    DEFAULT_UART_ADDR = typ.GROUDON_EARLY_UART_VA
end

region rodata
    align 8
hex_digits:
    byte "0123456789abcdef"
end

region bss, nobits, align=8
    uart_base_cur: reserve u64
    uart_kind_cur: reserve u32
    uart_pad:      reserve u32
    bss_canary:    reserve u64
end

region text
    // init_default() — configure safe architectural fallback UART before reading boot_info
    align 4
    contract init_default
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    init_default:
        do
            let k @ abi.arg0, addr_v @ abi.arg1
            frame save abi.lr, align 16
                k = DEFAULT_UART_KIND
                movi @addr_v, DEFAULT_UART_ADDR
                invoke init
            end
            ret
        end

    // init(arg0=uart_kind, arg1=uart_addr_or_va)
    // For MMIO UARTs (NS16550_MMIO / PL011), maps into GROUDON_EARLY_UART_VA + (addr & 0xfff)
    align 4
    contract init
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    init:
        do
            let kind @ abi.arg0, addr_v @ abi.arg1
            let ptr @ abi.arg2, tmp @ abi.t0

            if kind:32 == bi.UART_KIND_NONE then
                ret
            end

            // For MMIO UART kinds, convert physical address to early fixmap VA if needed
            if kind:32 == bi.UART_KIND_PL011 then
                addr_v &= typ.PAGE_OFFSET_MASK
                movi @tmp, typ.GROUDON_EARLY_UART_VA
                addr_v |= tmp
            end
            if kind:32 == bi.UART_KIND_NS16550_MMIO then
                addr_v &= typ.PAGE_OFFSET_MASK
                movi @tmp, typ.GROUDON_EARLY_UART_VA
                addr_v |= tmp
            end

            addr.near @ptr, uart_kind_cur
            mem32[ptr] = kind:32
            addr.near @ptr, uart_base_cur
            mem64[ptr] = addr_v

            if kind:32 == bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    // Probe NS16550 presence (LSR != 0xFF floating bus & SCR +7 readback)
                    mov rdx, @addr_v
                    add rdx, 5              // LSR (+5)
                    in al, dx
                    cmp al, 0xff
                    je .pio_absent
                    mov rdx, @addr_v
                    add rdx, 7              // SCR (+7)
                    mov al, 0x5a
                    out dx, al
                    in al, dx
                    cmp al, 0x5a
                    jne .pio_absent
                    // Initialize NS16550 115200 8N1 (port in @addr_v / rsi)
                    mov rdx, @addr_v
                    add rdx, 1              // IER = 0 (disable IRQs)
                    xor eax, eax
                    out dx, al
                    add rdx, 2              // LCR (+3) = 0x80 (DLAB=1)
                    mov al, 0x80
                    out dx, al
                    mov rdx, @addr_v        // DLL (+0) = 1 (115200 baud)
                    mov al, 1
                    out dx, al
                    inc rdx                 // DLM (+1) = 0
                    xor eax, eax
                    out dx, al
                    add rdx, 2              // LCR (+3) = 0x03 (8N1, DLAB=0)
                    mov al, 3
                    out dx, al
                    dec rdx                 // FCR (+2) = 0xC7 (enable & clear FIFOs)
                    mov al, 0xc7
                    out dx, al
                    add rdx, 2              // MCR (+4) = 0x03 (DTR | RTS)
                    mov al, 3
                    out dx, al
                    jmp .pio_done
                .pio_absent:
                    lea rdx, [rel uart_kind_cur]
                    mov dword [rdx], bi.UART_KIND_NONE
                .pio_done:
                elseif_arch aarch64
                end
            end
            ret
        end

    // putc(arg0=byte) — emit one byte to active early UART (adds CR before LF)
    align 4
    contract putc
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    putc:
        do
            let cbyte @ abi.arg0, base @ abi.arg1, kind @ abi.arg2
            let ptr @ abi.arg3, tmp @ abi.t0

            addr.near @ptr, uart_kind_cur
            kind:32 = mem32[ptr]
            if kind:32 == bi.UART_KIND_NONE then
                ret
            end
            addr.near @ptr, uart_base_cur
            base = mem64[ptr]

            if kind:32 == bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @base
                    add rdx, 5              // LSR (+5)
                .wait_pio:
                    in al, dx
                    test al, 0x20           // THRE
                    jz .wait_pio
                    mov rdx, @base
                    mov eax, @cbyte:32
                    out dx, al
                elseif_arch aarch64
                end
                ret
            end

            if kind:32 == bi.UART_KIND_PL011 then
                repeat
                    tmp:32 = mem32[base + PL011_FR_OFF]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    tmp:32 &= PL011_FR_TXFF
                until tmp:32 == 0
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
                mem32[base + PL011_DR_OFF] = cbyte:32
                ret
            end

            if kind:32 == bi.UART_KIND_NS16550_MMIO then
                repeat
                    tmp = mem8[base + NS16550_LSR_OFF]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    tmp:32 &= NS16550_LSR_THRE
                until tmp:32 ~= 0
                if_arch aarch64
                    dmb oshst
                elseif_arch x86
                end
                mem8[base] = cbyte
                ret
            end

            ret
        end

    // try_read_byte() -> (ret0=byte, ret1=1 if available else 0) — nonblocking dual-arch UART RX
    align 4
    contract try_read_byte
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.ret1, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    try_read_byte:
        do
            let r0 @ abi.ret0, r1 @ abi.ret1, base @ abi.arg2, ptr @ abi.t0

            addr.near @ptr, uart_kind_cur
            base:32 = mem32[ptr]
            if base:32 == bi.UART_KIND_NONE then
                goto .rx_none
            end
            addr.near @ptr, uart_base_cur
            ptr = mem64[ptr]

            if base:32 == bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @ptr
                    add rdx, 5              // LSR (+5)
                    xor eax, eax
                    in al, dx
                    cmp al, 0xff            // floating bus (absent UART)
                    je .rx_none_x86
                    test al, 0x01           // DR (Data Ready)
                    jz .rx_none_x86
                    mov rdx, @ptr
                    xor eax, eax
                    in al, dx
                    mov edx, 1
                    ret
                .rx_none_x86:
                    xor eax, eax
                    xor edx, edx
                    ret
                elseif_arch aarch64
                end
            elseif base:32 == bi.UART_KIND_PL011 then
                r0:32 = mem32[ptr + PL011_FR_OFF]
                if_arch aarch64
                    dmb oshld
                elseif_arch x86
                end
                r0:32 &= PL011_FR_RXFE
                if r0:32 == 0 then
                    r0:32 = mem32[ptr + PL011_DR_OFF]
                    r0 &= 0xff
                    r1 = 1
                    ret
                end
            elseif base:32 == bi.UART_KIND_NS16550_MMIO then
                r0 = mem8[ptr + NS16550_LSR_OFF]
                if_arch aarch64
                    dmb oshld
                elseif_arch x86
                end
                r0 &= NS16550_LSR_DR
                if r0 ~= 0 then
                    r0 = mem8[ptr]
                    r1 = 1
                    ret
                end
            end

        .rx_none:
            r0 = 0
            r1 = 0
            ret
        end

    // write_cstr(arg0=cstr_ptr) — write NUL-terminated UTF-8/ASCII string
    align 4
    contract write_cstr
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 32
        stack_net 0
    end
    write_cstr:
        do
            let in_p @ abi.arg0, cur @ abi.s0, cbyte @ abi.arg0
            frame save abi.lr, abi.s0, align 16
                cur = in_p
                while cur ~= 0 do
                    cbyte = mem8[cur]
                    if cbyte:32 == 0 then
                        break
                    end
                    invoke putc
                    cur += 1
                end
            end
            ret
        end

    // write_hex64(arg0=val) — write "0x" followed by 16 lowercase hex digits
    align 4
    contract write_hex64
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 48
        stack_net 0
    end
    write_hex64:
        do
            let in_v @ abi.arg0
            let val @ abi.s0, cnt @ abi.s1, tbl @ abi.s2
            let cbyte @ abi.arg0, nib @ abi.arg1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                val = in_v
                addr.near @tbl, hex_digits
                cbyte = '0'
                invoke putc
                cbyte = 'x'
                invoke putc
                cnt = 16
                repeat
                    nib = val
                    nib >>= 60
                    cbyte = mem8[tbl + nib]
                    invoke putc
                    val <<= 4
                    cnt -= 1
                until cnt == 0
            end
            ret
        end

    // write_i64_dec(arg0=val) — write signed 64-bit decimal integer
    align 4
    contract write_i64_dec
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, flags
        stack_max 96
        stack_net 0
    end
    write_i64_dec:
        do
            let in_v @ abi.arg0
            let val @ abi.s0, idx @ abi.s1, p @ abi.s2
            let cbyte @ abi.arg0, q @ abi.arg1, r @ abi.arg2, ten @ abi.arg3
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(buf: u8[24]), align 16
                val = in_v
                if val <s 0 then
                    cbyte = '-'
                    invoke putc
                    val = -val
                end
                addr_stack @p, frame.buf
                idx = 0
                repeat
                    if_arch x86
                        mov rax, @val
                        xor edx, edx
                        mov ecx, 10
                        div rcx
                        mov @val, rax
                        add dl, '0'
                    elseif_arch aarch64
                        mov @ten, 10
                        udiv @q, @val, @ten
                        msub @r, @q, @ten, @val
                        mov @val, @q
                        add @r, @r, '0'
                    end
                    mem8[p + idx] = r
                    idx += 1
                until val == 0
                repeat
                    idx -= 1
                    cbyte = mem8[p + idx]
                    invoke putc
                until idx == 0
            end
            ret
        end

    // drain() — wait until UART transmitter shift register is empty
    align 4
    contract drain
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    drain:
        do
            let base @ abi.arg0, kind @ abi.arg1, ptr @ abi.arg2, tmp @ abi.t0
            addr.near @ptr, uart_kind_cur
            kind:32 = mem32[ptr]
            if kind:32 == bi.UART_KIND_NONE then
                ret
            end
            addr.near @ptr, uart_base_cur
            base = mem64[ptr]

            if kind:32 == bi.UART_KIND_NS16550_PIO then
                if_arch x86
                    mov rdx, @base
                    add rdx, 5
                .wait_temt:
                    in al, dx
                    test al, 0x40           // TEMT (TX empty)
                    jz .wait_temt
                elseif_arch aarch64
                end
                ret
            end

            if kind:32 == bi.UART_KIND_PL011 then
                repeat
                    tmp:32 = mem32[base + PL011_FR_OFF]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    tmp:32 &= PL011_FR_BUSY
                until tmp:32 == 0
                ret
            end

            if kind:32 == bi.UART_KIND_NS16550_MMIO then
                repeat
                    tmp = mem8[base + NS16550_LSR_OFF]
                    if_arch aarch64
                        dmb oshld
                    elseif_arch x86
                    end
                    tmp:32 &= NS16550_LSR_TEMT
                until tmp:32 ~= 0
                ret
            end

            ret
        end
end
