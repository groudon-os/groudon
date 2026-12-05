// user/kahlua/kahlua_rt.asm — Kahlua Dual-Arch Portable Runtime Bridge & Read-Only String Table
// Zero-byte-on-import (`region rodata` + `region text`, compatible with both `--emit gex` and `--emit bin`).
// Matches `user/lib/groudon_user.asm` semantics 1:1 for i64/u64 div/mod, Lua 5.5 floor div/mod,
// IEEE-754 f64 SSE2/FP arithmetic, and memory primitives on both sysv_x64 and aapcs64.

// hydro: function rt_idiv_i64(a: i64, b: i64): i64
// hydro: function rt_imod_i64(a: i64, b: i64): i64
// hydro: function rt_udiv_u64(a: u64, b: u64): u64
// hydro: function rt_umod_u64(a: u64, b: u64): u64
// hydro: function rt_floor_div_i64(a: i64, b: i64): i64
// hydro: function rt_floor_mod_i64(a: i64, b: i64): i64
// hydro: function rt_f64_add(a: u64, b: u64): u64
// hydro: function rt_f64_sub(a: u64, b: u64): u64
// hydro: function rt_f64_mul(a: u64, b: u64): u64
// hydro: function rt_f64_div(a: u64, b: u64): u64
// hydro: function rt_i64_to_f64(a: i64): u64
// hydro: function rt_f64_to_i64(a: u64): i64
// hydro: function rt_f64_cmp(a: u64, b: u64): i64
// hydro: function rt_f64_floor(a: u64): u64
// hydro: function rt_f64_ceil(a: u64): u64
// hydro: function rt_memcpy(dst: *u8, src: *const u8, n: u64): *u8
// hydro: function rt_memset(dst: *u8, val: u64, n: u64): *u8
// hydro: function rt_memcmp(a: *const u8, b: *const u8, n: u64): i64
// hydro: function rt_str_ptr(id: u32): *const u8
// hydro: function rt_str_len(id: u32): u64
// hydro: function rt_host_call(fn_ptr: u64, vm: *u8, native_id: u32, nargs: u32): i64

if_arch x86
    bits 64
end

RT_STR_COUNT = 58

region rodata
    align 8
    rs_0:  byte "nil", 0
    rs_1:  byte "true", 0
    rs_2:  byte "false", 0
    rs_3:  byte "boolean", 0
    rs_4:  byte "number", 0
    rs_5:  byte "string", 0
    rs_6:  byte "table", 0
    rs_7:  byte "function", 0
    rs_8:  byte "userdata", 0
    rs_9:  byte "print", 0
    rs_10: byte "tostring", 0
    rs_11: byte "tonumber", 0
    rs_12: byte "type", 0
    rs_13: byte "pairs", 0
    rs_14: byte "ipairs", 0
    rs_15: byte "next", 0
    rs_16: byte "select", 0
    rs_17: byte "pcall", 0
    rs_18: byte "error", 0
    rs_19: byte "assert", 0
    rs_20: byte "create", 0
    rs_21: byte "insert", 0
    rs_22: byte "remove", 0
    rs_23: byte "concat", 0
    rs_24: byte "len", 0
    rs_25: byte "sub", 0
    rs_26: byte "find", 0
    rs_27: byte "lower", 0
    rs_28: byte "upper", 0
    rs_29: byte "math", 0
    rs_30: byte "abs", 0
    rs_31: byte "min", 0
    rs_32: byte "max", 0
    rs_33: byte "floor", 0
    rs_34: byte "ceil", 0
    rs_35: byte "n", 0
    rs_36: byte "_ENV", 0
    rs_37: byte "#", 0
    rs_38: byte "syntax error", 0
    rs_39: byte "attempt to assign to const variable", 0
    rs_40: byte "global already defined", 0
    rs_41: byte "attempt to divide by zero", 0
    rs_42: byte "attempt to perform arithmetic on invalid type", 0
    rs_43: byte "attempt to compare invalid types", 0
    rs_44: byte "attempt to index a non-table value", 0
    rs_45: byte "attempt to call a non-function value", 0
    rs_46: byte "attempt to concatenate invalid types", 0
    rs_47: byte "attempt to get length of invalid type", 0
    rs_48: byte "table index is nil or NaN", 0
    rs_49: byte "instruction fuel exhausted", 0
    rs_50: byte "out of memory", 0
    rs_51: byte "stack overflow", 0
    rs_52: byte "assertion failed!", 0
    rs_53: byte "bad argument", 0
    rs_54: byte "break outside loop", 0
    rs_55: byte "cannot use '...' outside a vararg function", 0
    rs_56: byte "inf", 0
    rs_57: byte "nan", 0

    align 8
    rs_offs:
        dword rs_0 - rs_0,   rs_1 - rs_0,   rs_2 - rs_0,   rs_3 - rs_0
        dword rs_4 - rs_0,   rs_5 - rs_0,   rs_6 - rs_0,   rs_7 - rs_0
        dword rs_8 - rs_0,   rs_9 - rs_0,   rs_10 - rs_0,  rs_11 - rs_0
        dword rs_12 - rs_0,  rs_13 - rs_0,  rs_14 - rs_0,  rs_15 - rs_0
        dword rs_16 - rs_0,  rs_17 - rs_0,  rs_18 - rs_0,  rs_19 - rs_0
        dword rs_20 - rs_0,  rs_21 - rs_0,  rs_22 - rs_0,  rs_23 - rs_0
        dword rs_24 - rs_0,  rs_25 - rs_0,  rs_26 - rs_0,  rs_27 - rs_0
        dword rs_28 - rs_0,  rs_29 - rs_0,  rs_30 - rs_0,  rs_31 - rs_0
        dword rs_32 - rs_0,  rs_33 - rs_0,  rs_34 - rs_0,  rs_35 - rs_0
        dword rs_36 - rs_0,  rs_37 - rs_0,  rs_38 - rs_0,  rs_39 - rs_0
        dword rs_40 - rs_0,  rs_41 - rs_0,  rs_42 - rs_0,  rs_43 - rs_0
        dword rs_44 - rs_0,  rs_45 - rs_0,  rs_46 - rs_0,  rs_47 - rs_0
        dword rs_48 - rs_0,  rs_49 - rs_0,  rs_50 - rs_0,  rs_51 - rs_0
        dword rs_52 - rs_0,  rs_53 - rs_0,  rs_54 - rs_0,  rs_55 - rs_0
        dword rs_56 - rs_0,  rs_57 - rs_0

    rs_lens:
        byte 3, 4, 5, 7, 6, 6, 5, 8
        byte 8, 5, 8, 8, 4, 5, 6, 4
        byte 6, 5, 5, 6, 6, 6, 6, 6
        byte 3, 3, 4, 5, 5, 4, 3, 3
        byte 3, 5, 4, 1, 4, 1, 12, 35
        byte 22, 25, 45, 32, 34, 36, 36, 37
        byte 25, 26, 13, 14, 17, 12, 18, 42
        byte 3, 3
end

region text
    align 4
    rt_idiv_i64:
        if_arch x86
            test rsi, rsi
            jz .idiv_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .idiv_do_x64
            cmp rsi, -1
            je .idiv_min_x64
        .idiv_do_x64:
            cqo
            idiv rsi
            ret
        .idiv_min_x64:
            ret
        .idiv_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .idiv_zero_a64
            sdiv x0, x0, x1
            ret
        .idiv_zero_a64:
            mov x0, #0
            ret
        end

    align 4
    rt_imod_i64:
        if_arch x86
            test rsi, rsi
            jz .imod_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .imod_do_x64
            cmp rsi, -1
            je .imod_zero_x64
        .imod_do_x64:
            cqo
            idiv rsi
            mov rax, rdx
            ret
        .imod_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .imod_zero_a64
            sdiv x2, x0, x1
            msub x0, x2, x1, x0
            ret
        .imod_zero_a64:
            mov x0, #0
            ret
        end

    align 4
    rt_udiv_u64:
        if_arch x86
            test rsi, rsi
            jz .udiv_zero_x64
            mov rax, rdi
            xor edx, edx
            div rsi
            ret
        .udiv_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .udiv_zero_a64
            udiv x0, x0, x1
            ret
        .udiv_zero_a64:
            mov x0, #0
            ret
        end

    align 4
    rt_umod_u64:
        if_arch x86
            test rsi, rsi
            jz .umod_zero_x64
            mov rax, rdi
            xor edx, edx
            div rsi
            mov rax, rdx
            ret
        .umod_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .umod_zero_a64
            udiv x2, x0, x1
            msub x0, x2, x1, x0
            ret
        .umod_zero_a64:
            mov x0, #0
            ret
        end

    align 4
    rt_floor_div_i64:
        if_arch x86
            test rsi, rsi
            jz .fdiv_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .fdiv_do_x64
            cmp rsi, -1
            je .fdiv_done_x64
        .fdiv_do_x64:
            cqo
            idiv rsi
            test rdx, rdx
            jz .fdiv_done_x64
            mov rcx, rdx
            xor rcx, rsi
            jns .fdiv_done_x64
            dec rax
        .fdiv_done_x64:
            ret
        .fdiv_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .fdiv_zero_a64
            sdiv x2, x0, x1
            msub x3, x2, x1, x0
            cbz x3, .fdiv_done_a64
            eor x4, x3, x1
            tbnz x4, #63, .fdiv_adj_a64
            mov x0, x2
            ret
        .fdiv_adj_a64:
            sub x0, x2, #1
            ret
        .fdiv_done_a64:
            mov x0, x2
            ret
        .fdiv_zero_a64:
            mov x0, #0
            ret
        end

    align 4
    rt_floor_mod_i64:
        if_arch x86
            test rsi, rsi
            jz .fmod_zero_x64
            mov rax, rdi
            mov rcx, 0x8000000000000000
            cmp rax, rcx
            jne .fmod_do_x64
            cmp rsi, -1
            je .fmod_zero_x64
        .fmod_do_x64:
            cqo
            idiv rsi
            mov rax, rdx
            test rax, rax
            jz .fmod_done_x64
            mov rcx, rax
            xor rcx, rsi
            jns .fmod_done_x64
            add rax, rsi
        .fmod_done_x64:
            ret
        .fmod_zero_x64:
            xor eax, eax
            ret
        elseif_arch aarch64
            cbz x1, .fmod_zero_a64
            sdiv x2, x0, x1
            msub x3, x2, x1, x0
            cbz x3, .fmod_done_a64
            eor x4, x3, x1
            tbnz x4, #63, .fmod_adj_a64
            mov x0, x3
            ret
        .fmod_adj_a64:
            add x0, x3, x1
            ret
        .fmod_done_a64:
            mov x0, x3
            ret
        .fmod_zero_a64:
            mov x0, #0
            ret
        end

    align 4
    rt_f64_add:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            addsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fadd d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    rt_f64_sub:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            subsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fsub d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    rt_f64_mul:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            mulsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fmul d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    rt_f64_div:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            divsd xmm0, xmm1
            movq rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fdiv d0, d0, d1
            fmov x0, d0
            ret
        end

    align 4
    rt_i64_to_f64:
        if_arch x86
            cvtsi2sd xmm0, rdi
            movq rax, xmm0
            ret
        elseif_arch aarch64
            scvtf d0, x0
            fmov x0, d0
            ret
        end

    align 4
    rt_f64_to_i64:
        if_arch x86
            movq xmm0, rdi
            cvttsd2si rax, xmm0
            ret
        elseif_arch aarch64
            fmov d0, x0
            fcvtzs x0, d0
            ret
        end

    align 4
    rt_f64_cmp:
        if_arch x86
            movq xmm0, rdi
            movq xmm1, rsi
            ucomisd xmm0, xmm1
            jp .fcmp_nan_x64
            jb .fcmp_lt_x64
            ja .fcmp_gt_x64
            xor eax, eax
            ret
        .fcmp_lt_x64:
            mov rax, -1
            ret
        .fcmp_gt_x64:
            mov eax, 1
            ret
        .fcmp_nan_x64:
            mov eax, 2
            ret
        elseif_arch aarch64
            fmov d0, x0
            fmov d1, x1
            fcmp d0, d1
            b.vs .fcmp_nan_a64
            b.lt .fcmp_lt_a64
            b.gt .fcmp_gt_a64
            mov x0, #0
            ret
        .fcmp_lt_a64:
            mov x0, #-1
            ret
        .fcmp_gt_a64:
            mov x0, #1
            ret
        .fcmp_nan_a64:
            mov x0, #2
            ret
        end

    align 4
    rt_f64_floor:
        do
            let x @ abi.s0, trunc_f @ abi.s1, exp @ abi.t0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                x := a0
                exp := x
                exp >>= 52
                exp &= 0x7ff
                if exp >=u 1075 then
                    r0 := x
                else
                    a0 := x
                    invoke rt_f64_to_i64
                    a0 := r0
                    invoke rt_i64_to_f64
                    trunc_f := r0
                    a0 := x
                    a1 := trunc_f
                    invoke rt_f64_cmp
                    if r0 <s 0 then
                        a0 := trunc_f
                        movi @a1, 0x3ff0000000000000
                        invoke rt_f64_sub
                    else
                        r0 := trunc_f
                    end
                end
            end
            ret
        end

    align 4
    rt_f64_ceil:
        do
            let x @ abi.s0, trunc_f @ abi.s1, exp @ abi.t0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                x := a0
                exp := x
                exp >>= 52
                exp &= 0x7ff
                if exp >=u 1075 then
                    r0 := x
                else
                    a0 := x
                    invoke rt_f64_to_i64
                    a0 := r0
                    invoke rt_i64_to_f64
                    trunc_f := r0
                    a0 := x
                    a1 := trunc_f
                    invoke rt_f64_cmp
                    if r0 == 1 then
                        a0 := trunc_f
                        movi @a1, 0x3ff0000000000000
                        invoke rt_f64_add
                    else
                        r0 := trunc_f
                    end
                end
            end
            ret
        end

    align 4
    rt_memcpy:
        do
            let dst @ abi.arg0, src @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, i @ abi.t0, b @ abi.t1
            i = 0
            while i <u n do
                b = mem8[src + i]
                mem8[dst + i] = b
                i += 1
            end
            r0 := dst
            ret
        end

    align 4
    rt_memset:
        do
            let dst @ abi.arg0, val @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, i @ abi.t0
            i = 0
            while i <u n do
                mem8[dst + i] = val
                i += 1
            end
            r0 := dst
            ret
        end

    align 4
    rt_memcmp:
        do
            let a @ abi.arg0, b @ abi.arg1, n @ abi.arg2, r0 @ abi.ret0, i @ abi.t0, x @ abi.t1, y @ abi.arg3
            i = 0
            while i <u n do
                x = mem8[a + i]
                y = mem8[b + i]
                if x ~= y then
                    if x <u y then
                        r0 = -1
                    else
                        r0 = 1
                    end
                    ret
                end
                i += 1
            end
            r0 = 0
            ret
        end

    align 4
    rt_str_ptr:
        do
            let id @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if id >=u RT_STR_COUNT then
                id = 0
            end
            addr @t0, rs_offs
            t1 := id
            t1 <<= 2
            t1 = mem32[t0 + t1]
            addr @t0, rs_0
            r0 := t0
            r0 += t1
            ret
        end

    align 4
    rt_str_len:
        do
            let id @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if id >=u RT_STR_COUNT then
                id = 0
            end
            addr @t0, rs_lens
            r0 = mem8[t0 + id]
            ret
        end

    align 4
    rt_host_call:
        if_arch x86
            test rdi, rdi
            jz .hc_null_x64
            mov rax, rdi
            mov rdi, rsi
            mov rsi, rdx
            mov rdx, rcx
            jmp rax
        .hc_null_x64:
            mov rax, -1
            ret
        elseif_arch aarch64
            cbz x0, .hc_null_a64
            mov x9, x0
            mov x0, x1
            mov x1, x2
            mov x2, x3
            br x9
        .hc_null_a64:
            mov x0, #-1
            ret
        end
end
