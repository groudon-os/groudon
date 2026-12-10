// src/l1_hal/rtc_rng.asm — L1 HAL: Wall-Clock RTC (CMOS MC146818 / PL031) & Hardware Entropy + ChaCha20 CSPRNG
// Pure L1 leaf: imports ONLY l0/* per G5, zero-byte-on-import outside regions, --no-simd clean, stack_max <= 384.

import "l0/errors.asm" as err

NS_PER_SEC          = 1000000000
CMOS_ADDR_PORT      = 0x70
CMOS_DATA_PORT      = 0x71
CMOS_UIP_MAX_SPINS  = 100000
CMOS_STABLE_MAX_TRY = 16
HW_RNG_MAX_RETRIES  = 32

// rng_hw_caps bitmask
RNG_CAP_HW_RAND     = 1 << 0        // x86_64 RDRAND or aarch64 FEAT_RNG RNDR
RNG_CAP_RDSEED      = 1 << 1        // x86_64 RDSEED
RNG_CAP_SEEDED      = 1 << 2        // ChaCha20 CSPRNG state seeded

// ChaCha20 "expand 32-byte k" little-endian constants
CHACHA_CONST_0      = 0x61707865
CHACHA_CONST_1      = 0x3320646e
CHACHA_CONST_2      = 0x79622d32
CHACHA_CONST_3      = 0x6b206574

// Distinct 64-bit domain separation constants for SplitMix64 seed conditioning
RNG_DOMAIN_KEY_STEP = 0x9e3779b97f4a7c15
RNG_DOMAIN_NONCE    = 0x6a09e667f3bcc908
RNG_DOMAIN_FILL     = 0xbb67ae8584caa73b

region bss, nobits, align=64
    // Cache line 0: Wall-clock RTC anchor (boot UTC epoch ns + corresponding monotonic ns)
    rtc_boot_epoch_ns:  reserve u64
    rtc_boot_mono_ns:   reserve u64
    rtc_valid:          reserve u32
    rtc_pad0:           reserve u32
    rtc_line_pad:       reserve u8[40]

    // Cache line 1: ChaCha20 CSPRNG state (guarded by IRQ-safe atomic rng_lock)
    rng_lock:           reserve u32
    rng_hw_caps:        reserve u32
    rng_counter:        reserve u64
    rng_nonce:          reserve u64
    rng_key:            reserve u8[32]
    rng_line_pad:       reserve u8[8]
end

region text
    // =========================================================================
    // Wall-Clock Real-Time Clock (UTC Unix Epoch Nanoseconds)
    // =========================================================================

    // rtc_days_from_civil(arg0=year, arg1=month, arg2=day) -> ret0=days_since_1970_01_01
    // Howard Hinnant's exact Gregorian civil-to-days formula (valid for all years >= 1970).
    align 4
    contract rtc_days_from_civil
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    rtc_days_from_civil:
        do
            let y @ abi.arg0, m @ abi.arg1, d @ abi.arg2
            let d_save @ abi.arg4, m_save @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0

            d_save := d
            m_save := m
            if m_save <=u 2 then
                y -= 1
            end

            // era = y / 400 (into arg0), yoe = y % 400 (into arg1)
            if_arch x86
                mov rax, rdi
                xor edx, edx
                mov ecx, 400
                div rcx
                mov rdi, rax                            // arg0 = era
                mov rsi, rdx                            // arg1 = yoe
            elseif_arch aarch64
                mov x10, 400
                udiv x9, x0, x10
                msub x1, x9, x10, x0                    // arg1 = yoe
                mov x0, x9                              // arg0 = era
            end

            // mp = (m > 2) ? (m - 3) : (m + 9)
            if m_save >u 2 then
                t0 = m_save
                t0 -= 3
            else
                t0 = m_save
                t0 += 9
            end

            // doy = (153 * mp + 2) / 5 + d - 1  (153 = 128 + 16 + 8 + 1)
            t1 = t0
            t1 <<= 7
            d = t0
            d <<= 4
            t1 += d
            d = t0
            d <<= 3
            t1 += d
            t1 += t0
            t1 += 2
            if_arch x86
                mov rax, @t1
                xor edx, edx
                mov ecx, 5
                div rcx
                mov @t0, rax
            elseif_arch aarch64
                mov x2, 5
                udiv @t0, @t1, x2
            end
            t0 += d_save
            t0 -= 1
            m_save := t0                                // arg5 = doy

            // t1 = yoe / 100
            if_arch x86
                mov rax, rsi
                xor edx, edx
                mov ecx, 100
                div rcx
                mov @t1, rax
            elseif_arch aarch64
                mov x2, 100
                udiv @t1, x1, x2
            end

            // doe = yoe * 365 + (yoe >> 2) - (yoe / 100) + doy
            if_arch x86
                imul @t0, rsi, 365
            elseif_arch aarch64
                mov x2, 365
                mul @t0, x1, x2
            end
            d = m                                       // arg2 = yoe (arg1)
            d >>= 2
            t0 += d
            t0 -= t1
            t0 += m_save                                // t0 = doe

            // days = era * 146097 + doe - 719468
            movi @t1, 146097
            if_arch x86
                imul rax, rdi, 146097
            elseif_arch aarch64
                mul x0, x0, @t1
            end
            r0 += t0
            movi @t1, 719468
            r0 -= t1
            ret
        end

if_arch x86
    // cmos_read_reg(arg0=reg_idx) -> ret0=u8
    align 4
    contract cmos_read_reg
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    cmos_read_reg:
        mov eax, edi
        and eax, 0x7f
        out CMOS_ADDR_PORT, al
        xor eax, eax
        in al, CMOS_DATA_PORT
        ret

    // cmos_wait_uip() -> ret0=0 if ready, 1 if timed out
    align 4
    contract cmos_wait_uip
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg3, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    cmos_wait_uip:
        mov ecx, CMOS_UIP_MAX_SPINS
    .uip_spin:
        mov al, 0x0a
        out CMOS_ADDR_PORT, al
        in al, CMOS_DATA_PORT
        test al, 0x80
        jz .uip_ready
        pause
        dec ecx
        jnz .uip_spin
        mov eax, 1
        ret
    .uip_ready:
        xor eax, eax
        ret

    // cmos_read_sample(arg0=dst_8b_ptr) — reads sec,min,hr,day,mon,yr,cent,regb into 8-byte buffer
    align 4
    contract cmos_read_sample
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.ret0, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    cmos_read_sample:
        do
            let in_dst @ abi.arg0, dst @ abi.t0, a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, align 16
                dst = in_dst
                a0 = 0x00
                invoke cmos_read_reg
                mem8[dst + 0] = r0
                a0 = 0x02
                invoke cmos_read_reg
                mem8[dst + 1] = r0
                a0 = 0x04
                invoke cmos_read_reg
                mem8[dst + 2] = r0
                a0 = 0x07
                invoke cmos_read_reg
                mem8[dst + 3] = r0
                a0 = 0x08
                invoke cmos_read_reg
                mem8[dst + 4] = r0
                a0 = 0x09
                invoke cmos_read_reg
                mem8[dst + 5] = r0
                a0 = 0x32
                invoke cmos_read_reg
                mem8[dst + 6] = r0
                a0 = 0x0b
                invoke cmos_read_reg
                mem8[dst + 7] = r0
            end
            ret
        end

    // cmos_bcd_to_bin(arg0=bcd_byte) -> ret0=binary_byte
    align 4
    contract cmos_bcd_to_bin
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, flags
        stack_max 0
        stack_net 0
    end
    cmos_bcd_to_bin:
        mov eax, edi
        shr eax, 4
        imul eax, eax, 10
        mov r10d, edi
        and r10d, 0x0f
        add eax, r10d
        ret
    // cmos_read_epoch_sec() -> (ret0=epoch_sec, ret1=valid [1=ok, 0=fail])
    // Probes CMOS MC146818 (ports 0x70/0x71) with bounded UIP wait, double-read stability,
    // BCD/binary & 12h/24h decoding, century reg 0x32 fallback, and Howard Hinnant Gregorian math.
    align 4
    contract cmos_read_epoch_sec
        inputs    none
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 128
        stack_net 0
    end
    cmos_read_epoch_sec:
        do
            let yr @ abi.s0, mon @ abi.s1, day @ abi.s2, hr @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(s1: u8[8], s2: u8[8], min_s: u64, sec_s: u64), align 16
                // Reject floating bus / absent CMOS (RegA == 0xFF && RegB == 0xFF)
                a0 = 0x0a
                invoke cmos_read_reg
                t0 := r0
                a0 = 0x0b
                invoke cmos_read_reg
                if t0 == 0xff then
                    if r0 == 0xff then
                        goto .cmos_fail
                    end
                end

                // Double-read stability loop (bounded by CMOS_STABLE_MAX_TRY)
                yr = 0                              // attempt counter
                mon = 0                             // stable flag
                while yr <u CMOS_STABLE_MAX_TRY do
                    invoke cmos_wait_uip
                    if r0 ~= 0 then
                        goto .cmos_fail
                    end
                    addr_stack @a0, frame.s1
                    invoke cmos_read_sample

                    invoke cmos_wait_uip
                    if r0 ~= 0 then
                        goto .cmos_fail
                    end
                    addr_stack @a0, frame.s2
                    invoke cmos_read_sample

                    t0 = mem64[stack + frame.s1]
                    t1 = mem64[stack + frame.s2]
                    if t0 == t1 then
                        mon = 1
                        break
                    end
                    yr += 1
                end
                if mon == 0 then
                    goto .cmos_fail
                end

                // Extract fields from stable sample s1[0..7]
                t0 = mem8[stack + frame.s1 + 0]     // sec
                mem64[stack + frame.sec_s] = t0
                t0 = mem8[stack + frame.s1 + 1]     // min
                mem64[stack + frame.min_s] = t0
                hr = mem8[stack + frame.s1 + 2]     // hr (may have bit7=PM in 12h mode)
                day = mem8[stack + frame.s1 + 3]    // day
                mon = mem8[stack + frame.s1 + 4]    // mon
                yr = mem8[stack + frame.s1 + 5]     // yr (0..99)
                a1 = mem8[stack + frame.s1 + 6]     // century reg 0x32
                a2 = mem8[stack + frame.s1 + 7]     // status reg B

                // Preserve PM bit before BCD decode if 12-hour mode (RegB bit 1 == 0)
                t1 = a2
                t1 &= 0x02
                t0 = 0                              // pm_flag
                if t1 == 0 then
                    t0 = hr
                    t0 &= 0x80
                    hr &= 0x7f
                end
                mem8[stack + frame.s2 + 0] = t0     // pm_flag
                mem8[stack + frame.s2 + 1] = a2     // regb
                mem8[stack + frame.s2 + 2] = a1     // raw century

                // BCD -> binary if Status Reg B bit 2 (DM) == 0
                t1 = a2
                t1 &= 0x04
                if t1 == 0 then
                    a0 = mem64[stack + frame.sec_s]
                    invoke cmos_bcd_to_bin
                    mem64[stack + frame.sec_s] = r0

                    a0 = mem64[stack + frame.min_s]
                    invoke cmos_bcd_to_bin
                    mem64[stack + frame.min_s] = r0

                    a0 := hr
                    invoke cmos_bcd_to_bin
                    hr := r0

                    a0 := day
                    invoke cmos_bcd_to_bin
                    day := r0

                    a0 := mon
                    invoke cmos_bcd_to_bin
                    mon := r0

                    a0 := yr
                    invoke cmos_bcd_to_bin
                    yr := r0

                    a0 = mem8[stack + frame.s2 + 2]
                    invoke cmos_bcd_to_bin
                    mem8[stack + frame.s2 + 2] = r0
                end

                // Finish 12-hour -> 24-hour conversion if RegB bit 1 == 0
                t1 = mem8[stack + frame.s2 + 1]
                t1 &= 0x02
                if t1 == 0 then
                    t0 = mem8[stack + frame.s2 + 0] // pm_flag
                    if t0 == 0 then
                        if hr == 12 then
                            hr = 0
                        end
                    else
                        if hr <u 12 then
                            hr += 12
                        end
                    end
                end

                // Full year: use century reg 0x32 when valid [19..29], else fallback to 2000 + yr
                t0 = mem8[stack + frame.s2 + 2]
                if t0 >=u 19 then
                    if t0 <=u 29 then
                        if_arch x86
                            imul @t0, @t0, 100
                        elseif_arch aarch64
                        end
                        yr += t0
                    else
                        yr += 2000
                    end
                else
                    yr += 2000
                end

                // Range-validate decoded fields before computing Unix epoch
                if yr <u 1970 then
                    goto .cmos_fail
                end
                if yr >u 2260 then
                    goto .cmos_fail
                end
                if mon <u 1 then
                    goto .cmos_fail
                end
                if mon >u 12 then
                    goto .cmos_fail
                end
                if day <u 1 then
                    goto .cmos_fail
                end
                if day >u 31 then
                    goto .cmos_fail
                end
                if hr >u 23 then
                    goto .cmos_fail
                end
                t0 = mem64[stack + frame.min_s]
                if t0 >u 59 then
                    goto .cmos_fail
                end
                t0 = mem64[stack + frame.sec_s]
                if t0 >u 60 then
                    goto .cmos_fail
                end
                if t0 == 60 then
                    t0 = 59
                    mem64[stack + frame.sec_s] = t0
                end

                // Convert (yr, mon, day) -> days since 1970-01-01
                a0 := yr
                a1 := mon
                a2 := day
                invoke rtc_days_from_civil

                // epoch_sec = days * 86400 + hr * 3600 + min * 60 + sec
                t1 = mem64[stack + frame.min_s]
                if_arch x86
                    imul rax, rax, 86400
                    imul @t0, @hr, 3600
                    add rax, @t0
                    imul @t0, @t1, 60
                    add rax, @t0
                elseif_arch aarch64
                end
                t0 = mem64[stack + frame.sec_s]
                r0 += t0
                r1 = 1
                goto .cmos_done
            .cmos_fail:
                r0 = 0
                r1 = 0
            .cmos_done:
            end
            ret
        end
end

    // rtc_init(arg0=pl031_va_or_0, arg1=mono_now_ns) -> ret0=boot_epoch_sec (0 if unavailable)
    // x86_64: probes CMOS MC146818 (ports 0x70/0x71).
    // aarch64: reads 32-bit Unix epoch seconds from PL031_DR ([pl031_va + 0x00]) when pl031_va != 0.
    align 4
    contract rtc_init
        inputs    abi.arg0, abi.arg1
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
    rtc_init:
        do
            let in_va @ abi.arg0, in_mono @ abi.arg1
            let mono @ abi.s0, sec @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                mono = in_mono
                if_arch x86
                    call cmos_read_epoch_sec
                elseif_arch aarch64
                    cbz @in_va, .a64_rtc_none
                    ldr w0, [@in_va]                    // PL031_DR at +0x00
                    dmb oshld
                    mov x1, 1
                    b .a64_rtc_got
                .a64_rtc_none:
                    mov x0, 0
                    mov x1, 0
                .a64_rtc_got:
                end

                if r1 == 0 then
                    addr @a0, rtc_valid
                    t0 = 0
                    mem32[a0] = t0:32
                    r0 = 0
                    goto .rtc_done
                end

                sec := r0
                movi @t1, NS_PER_SEC
                if_arch x86
                    imul @t0, @sec, NS_PER_SEC
                elseif_arch aarch64
                    mul @t0, @sec, @t1
                end
                addr @a0, rtc_boot_epoch_ns
                mem64[a0] = t0
                addr @a0, rtc_boot_mono_ns
                mem64[a0] = mono
                addr @a0, rtc_valid
                t0 = 1
                mem32[a0] = t0:32
                r0 := sec
            .rtc_done:
            end
            ret
        end

    // rtc_now_ns(arg0=mono_now_ns) -> (ret0=epoch_ns, ret1=err)
    // Returns (0, ERR_UNSUPPORTED) if RTC was not initialized, else (rtc_boot_epoch_ns + delta, OK).
    align 4
    contract rtc_now_ns
        inputs    abi.arg0
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    rtc_now_ns:
        do
            let mono @ abi.arg0, p @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @p, rtc_valid
            t0:32 = mem32[p]
            if t0 == 0 then
                r0 = 0
                r1 = err.ERR_UNSUPPORTED
                ret
            end
            addr @p, rtc_boot_mono_ns
            t1 = mem64[p]
            if mono >=u t1 then
                t0 = mono
                t0 -= t1
            else
                t0 = 0
            end
            addr @p, rtc_boot_epoch_ns
            r0 = mem64[p]
            r0 += t0
            r1 = err.OK
            ret
        end

    // =========================================================================
    // IRQ-Safe Inline Atomic Spinlock for CSPRNG State (Zero External Deps)
    // =========================================================================

    // rng_lock_acquire() -> ret0=saved_irq_flags
    align 4
    contract rng_lock_acquire
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    rng_lock_acquire:
        do
            if_arch x86
                pushfq
                pop rdx
                cli
                lea r10, [rel rng_lock]
                mov ecx, 1
            .rng_spin_x64:
                xor eax, eax
                lock cmpxchg dword [r10], ecx
                jz .rng_got_x64
            .rng_wait_x64:
                pause
                cmp dword [r10], 0
                jne .rng_wait_x64
                jmp .rng_spin_x64
            .rng_got_x64:
                mov rax, rdx
            elseif_arch aarch64
                mrs x0, daif
                msr daifset, 2
                adrp x9, rng_lock
                add x9, x9, (rng_lock & 0xfff)
                mov w10, 1
            .rng_spin_a64:
                ldaxr w2, [x9]
                cbnz w2, .rng_wait_a64
                stlxr w3, w10, [x9]
                cbnz w3, .rng_spin_a64
                b .rng_got_a64
            .rng_wait_a64:
                clrex
                yield
                ldar w2, [x9]
                cbnz w2, .rng_wait_a64
                b .rng_spin_a64
            .rng_got_a64:
            end
            ret
        end

    // rng_lock_release(arg0=saved_irq_flags)
    align 4
    contract rng_lock_release
        inputs    abi.arg0
        outputs   none
        clobbers  abi.t0, flags
        stack_max 0
        stack_net 0
    end
    rng_lock_release:
        do
            if_arch x86
                lea r10, [rel rng_lock]
                mov dword [r10], 0
                test rdi, (1 << 9)                      // RFLAGS.IF
                jz .rng_rel_keep_x64
                sti
            .rng_rel_keep_x64:
            elseif_arch aarch64
                adrp x9, rng_lock
                add x9, x9, (rng_lock & 0xfff)
                stlr wzr, [x9]
                msr daif, x0
            end
            ret
        end

    // =========================================================================
    // Hardware CPU Entropy Probing & Sampling (RDRAND / RDSEED / RNDR + TSC/CNTVCT)
    // =========================================================================

    // rng_read_cycle_counter() -> ret0=u64 (RDTSC on x86_64, CNTVCT_EL0 on aarch64)
    align 4
    contract rng_read_cycle_counter
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg2, abi.ret0, flags
        stack_max 0
        stack_net 0
    end
    rng_read_cycle_counter:
        do
            if_arch x86
                rdtsc
                shl rdx, 32
                or rax, rdx
            elseif_arch aarch64
                mrs x0, cntvct_el0
            end
            ret
        end

    // rng_hw_sample64(arg0=prefer_rdseed) -> ret0=64-bit hardware entropy (fallback to cycle counter)
    align 4
    contract rng_hw_sample64
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    rng_hw_sample64:
        do
            if_arch x86
                lea r10, [rel rng_hw_caps]
                mov r11d, dword [r10]
                test rdi, rdi
                jz .try_rdrand
                test r11d, RNG_CAP_RDSEED
                jz .try_rdrand
                mov ecx, HW_RNG_MAX_RETRIES
            .rdseed_loop:
                rdseed rax
                jc .hw_ok_x64
                pause
                dec ecx
                jnz .rdseed_loop
            .try_rdrand:
                test r11d, RNG_CAP_HW_RAND
                jz .fallback_x64
                mov ecx, HW_RNG_MAX_RETRIES
            .rdrand_loop:
                rdrand rax
                jc .hw_ok_x64
                pause
                dec ecx
                jnz .rdrand_loop
            .fallback_x64:
                rdtsc
                shl rdx, 32
                or rax, rdx
            .hw_ok_x64:
            elseif_arch aarch64
                adrp x9, rng_hw_caps
                add x9, x9, (rng_hw_caps & 0xfff)
                ldr w10, [x9]
                tst w10, RNG_CAP_HW_RAND
                b.eq .fallback_a64
                mov w2, HW_RNG_MAX_RETRIES
            .rndr_loop:
                mrs x0, s3_3_c2_c4_0                    // RNDR: NZCV=0000 (Z=0) on success, 0100 (Z=1) on failure
                b.ne .hw_ok_a64
                yield
                subs w2, w2, 1
                b.ne .rndr_loop
            .fallback_a64:
                mrs x0, cntvct_el0
            .hw_ok_a64:
            end
            ret
        end

    // rng_splitmix64(arg0=x) -> ret0=avalanched u64 (pure integer bit-mixer for seed conditioning)
    align 4
    contract rng_splitmix64
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
    rng_splitmix64:
        do
            let x @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            r0 := x
            t0 = r0
            t0 >>= 30
            r0 ^= t0
            movi @t1, 0xbf58476d1ce4e5b9
            if_arch x86
                imul @r0, @t1
            elseif_arch aarch64
                mul @r0, @r0, @t1
            end
            t0 = r0
            t0 >>= 27
            r0 ^= t0
            movi @t1, 0x94d049bb133111eb
            if_arch x86
                imul @r0, @t1
            elseif_arch aarch64
                mul @r0, @r0, @t1
            end
            t0 = r0
            t0 >>= 31
            r0 ^= t0
            ret
        end

    // =========================================================================
    // Freestanding ChaCha20 Core (20-Round Quarter-Round, Pure 32-bit Integer)
    // =========================================================================

    // chacha20_qr(arg0=work_ptr, arg1=off_a, arg2=off_b, arg3=off_c, arg4=off_d)
    // Byte offsets off_{a,b,c,d} in {0, 4, ..., 60}. Pure 32-bit integer ops (--no-simd).
    align 4
if_arch aarch64
    contract chacha20_qr
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg5, x6, abi.t0, abi.t1
        stack_max 0
        stack_net 0
    end
elseif_arch x86
    contract chacha20_qr
        inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
        outputs   none
        clobbers  abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 0
        stack_net 0
    end
end
    chacha20_qr:
        do
            if_arch x86
                mov eax,  dword [rdi + rsi]
                mov r9d,  dword [rdi + rdx]
                mov r10d, dword [rdi + rcx]
                mov r11d, dword [rdi + r8]

                add eax, r9d
                xor r11d, eax
                rol r11d, 16

                add r10d, r11d
                xor r9d, r10d
                rol r9d, 12

                add eax, r9d
                xor r11d, eax
                rol r11d, 8

                add r10d, r11d
                xor r9d, r10d
                rol r9d, 7

                mov dword [rdi + rsi], eax
                mov dword [rdi + rdx], r9d
                mov dword [rdi + rcx], r10d
                mov dword [rdi + r8],  r11d
            elseif_arch aarch64
                ldr w5,  [x0, x1]
                ldr w6,  [x0, x2]
                ldr w9,  [x0, x3]
                ldr w10, [x0, x4]

                add w5, w5, w6
                eor w10, w10, w5
                ror w10, w10, 16

                add w9, w9, w10
                eor w6, w6, w9
                ror w6, w6, 20

                add w5, w5, w6
                eor w10, w10, w5
                ror w10, w10, 24

                add w9, w9, w10
                eor w6, w6, w9
                ror w6, w6, 25

                str w5,  [x0, x1]
                str w6,  [x0, x2]
                str w9,  [x0, x3]
                str w10, [x0, x4]
            end
            ret
        end

    // chacha20_block(arg0=out_64b_ptr) — generates one 64-byte ChaCha20 keystream block from BSS state.
    // Caller MUST hold rng_lock. Zeroes local init_st & work_st on stack before returning.
    align 4
if_arch aarch64
    contract chacha20_block
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
elseif_arch x86
    contract chacha20_block
        inputs    abi.arg0
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 192
        stack_net 0
    end
end
    chacha20_block:
        do
            let in_out @ abi.arg0
            let outp @ abi.s0, wptr @ abi.s1, rnd @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(init_st: u32[16], work_st: u32[16]), align 16
                outp = in_out

                // Populate 64-byte initial ChaCha20 matrix: constants, 256-bit key, 64-bit counter, 64-bit nonce
                movi @t0, CHACHA_CONST_0
                mem32[stack + frame.init_st + 0] = t0:32
                movi @t0, CHACHA_CONST_1
                mem32[stack + frame.init_st + 4] = t0:32
                movi @t0, CHACHA_CONST_2
                mem32[stack + frame.init_st + 8] = t0:32
                movi @t0, CHACHA_CONST_3
                mem32[stack + frame.init_st + 12] = t0:32

                addr @a1, rng_key
                t0 = mem64[a1 + 0]
                mem64[stack + frame.init_st + 16] = t0
                t0 = mem64[a1 + 8]
                mem64[stack + frame.init_st + 24] = t0
                t0 = mem64[a1 + 16]
                mem64[stack + frame.init_st + 32] = t0
                t0 = mem64[a1 + 24]
                mem64[stack + frame.init_st + 40] = t0

                addr @a1, rng_counter
                t0 = mem64[a1]
                mem64[stack + frame.init_st + 48] = t0
                addr @a1, rng_nonce
                t0 = mem64[a1]
                mem64[stack + frame.init_st + 56] = t0

                // Copy init_st -> work_st (64 bytes)
                addr_stack @a1, frame.init_st
                addr_stack @wptr, frame.work_st
                a2 = 0
                while a2 <u 64 do
                    t0 = mem64[a1 + a2]
                    mem64[wptr + a2] = t0
                    a2 += 8
                end

                // 10 double-rounds (20 rounds total: 4 column QR + 4 diagonal QR)
                rnd = 10
                while rnd ~= 0 do
                    // Column rounds
                    a0 := wptr
                    a1 = 0
                    a2 = 16
                    a3 = 32
                    a4 = 48
                    invoke chacha20_qr

                    a0 := wptr
                    a1 = 4
                    a2 = 20
                    a3 = 36
                    a4 = 52
                    invoke chacha20_qr

                    a0 := wptr
                    a1 = 8
                    a2 = 24
                    a3 = 40
                    a4 = 56
                    invoke chacha20_qr

                    a0 := wptr
                    a1 = 12
                    a2 = 28
                    a3 = 44
                    a4 = 60
                    invoke chacha20_qr

                    // Diagonal rounds
                    a0 := wptr
                    a1 = 0
                    a2 = 20
                    a3 = 40
                    a4 = 60
                    invoke chacha20_qr

                    a0 := wptr
                    a1 = 4
                    a2 = 24
                    a3 = 44
                    a4 = 48
                    invoke chacha20_qr

                    a0 := wptr
                    a1 = 8
                    a2 = 28
                    a3 = 32
                    a4 = 52
                    invoke chacha20_qr

                    a0 := wptr
                    a1 = 12
                    a2 = 16
                    a3 = 36
                    a4 = 56
                    invoke chacha20_qr

                    rnd -= 1
                end

                // Feed-forward: out[i] = (work_st[i] + init_st[i]) mod 2^32
                addr_stack @a1, frame.init_st
                a2 = 0
                while a2 <u 64 do
                    t0:32 = mem32[wptr + a2]
                    t1:32 = mem32[a1 + a2]
                    t0:32 += t1:32
                    mem32[outp + a2] = t0:32
                    a2 += 4
                end

                // Scrub local init_st and work_st on stack
                t0 = 0
                a2 = 0
                while a2 <u 64 do
                    mem64[a1 + a2] = t0
                    mem64[wptr + a2] = t0
                    a2 += 8
                end
            end
            ret
        end

    // =========================================================================
    // Public CSPRNG API: rng_init, rng_mix_seed, rng_fill_bytes, rng_hw_caps_get
    // =========================================================================

    // rng_probe_hw_caps() -> ret0=hardware RNG capability mask (RNG_CAP_HW_RAND | RNG_CAP_RDSEED)
    align 4
    contract rng_probe_hw_caps
        inputs    none
        outputs   abi.ret0
        clobbers  abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 16
        stack_net 0
    end
    rng_probe_hw_caps:
        do
            if_arch x86
                push rbx
                xor r11d, r11d
                xor eax, eax
                cpuid
                mov r10d, eax
                cmp r10d, 1
                jb .rng_probe_done_x64
                mov eax, 1
                xor ecx, ecx
                cpuid
                test ecx, (1 << 30)                     // CPUID(1).ECX[30] = RDRAND
                jz .rng_no_rdrand
                or r11d, RNG_CAP_HW_RAND
            .rng_no_rdrand:
                cmp r10d, 7
                jb .rng_probe_done_x64
                mov eax, 7
                xor ecx, ecx
                cpuid
                test ebx, (1 << 18)                     // CPUID(7,0).EBX[18] = RDSEED
                jz .rng_probe_done_x64
                or r11d, RNG_CAP_RDSEED
            .rng_probe_done_x64:
                mov eax, r11d
                pop rbx
            elseif_arch aarch64
                mov x0, 0
                mrs x9, id_aa64isar0_el1
                lsr x10, x9, 60                         // ID_AA64ISAR0_EL1[63:60] RNDR >= 1
                cbz x10, .rng_probe_done_a64
                orr x0, x0, RNG_CAP_HW_RAND
            .rng_probe_done_a64:
            end
            ret
        end

    // rng_init(arg0=mono_now_ns) -> ret0=hw_flags (RNG_CAP_*)
    // Probes CPU hardware RNG (RDRAND/RDSEED on x86_64, RNDR on aarch64) and seeds ChaCha20 state.
    align 4
if_arch aarch64
    contract rng_init
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
elseif_arch x86
    contract rng_init
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
end
    rng_init:
        do
            let in_mono @ abi.arg0
            let mono @ abi.s0, caps @ abi.s1, saved @ abi.s2, idx @ abi.s3, kptr @ abi.s4
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(tmp_blk: u8[64]), align 16
                mono = in_mono

                // 1. Probe hardware RNG capabilities
                invoke rng_probe_hw_caps
                caps := r0

                // 2. Acquire IRQ-safe lock, publish detected hw_caps, and seed ChaCha20 key/nonce/counter
                invoke rng_lock_acquire
                saved := r0

                addr @kptr, rng_hw_caps
                t0:32 = mem32[kptr]
                caps |= t0
                mem32[kptr] = caps:32

                // Snapshot boot UTC epoch ns if RTC was initialized (overwritten & scrubbed in step 3)
                addr @kptr, rtc_valid
                t0:32 = mem32[kptr]
                if t0:32 ~= 0 then
                    addr @kptr, rtc_boot_epoch_ns
                    t0 = mem64[kptr]
                else
                    t0 = 0
                end
                mem64[stack + frame.tmp_blk + 0] = t0

                // Mix (cycle_cnt, mono_now_ns, rtc_boot_epoch_ns, domain_const) via SplitMix64;
                // only invoke rng_hw_sample64 when real HW RDRAND/RDSEED/RNDR is present (never XOR cycle_cnt with itself!).
                addr @kptr, rng_key
                idx = 0
                while idx <u 32 do
                    invoke rng_read_cycle_counter
                    a0 := r0
                    a0 += idx
                    movi @t0, RNG_DOMAIN_KEY_STEP
                    a0 ^= t0
                    invoke rng_splitmix64
                    a0 := r0
                    a0 ^= mono
                    t0 = mem64[stack + frame.tmp_blk + 0]
                    a0 += t0
                    invoke rng_splitmix64
                    t0 = caps
                    t0 &= (RNG_CAP_HW_RAND | RNG_CAP_RDSEED)
                    if t0 ~= 0 then
                        mem64[stack + frame.tmp_blk + 8] = r0
                        a0 = 1                              // prefer RDSEED when available
                        invoke rng_hw_sample64
                        t1 = mem64[stack + frame.tmp_blk + 8]
                        a0 := r0
                        a0 ^= t1
                        invoke rng_splitmix64
                    end
                    t0 = mem64[kptr + idx]
                    t0 ^= r0
                    mem64[kptr + idx] = t0
                    idx += 8
                end

                invoke rng_read_cycle_counter
                a0 := r0
                movi @t0, RNG_DOMAIN_NONCE
                a0 ^= t0
                invoke rng_splitmix64
                a0 := r0
                a0 ^= mono
                t0 = mem64[stack + frame.tmp_blk + 0]
                a0 += t0
                invoke rng_splitmix64
                t0 = caps
                t0 &= (RNG_CAP_HW_RAND | RNG_CAP_RDSEED)
                if t0 ~= 0 then
                    mem64[stack + frame.tmp_blk + 8] = r0
                    a0 = 1
                    invoke rng_hw_sample64
                    t1 = mem64[stack + frame.tmp_blk + 8]
                    a0 := r0
                    a0 ^= t1
                    invoke rng_splitmix64
                end
                addr @kptr, rng_nonce
                t0 = mem64[kptr]
                t0 ^= r0
                mem64[kptr] = t0

                addr @kptr, rng_counter
                t0 = mem64[kptr]
                t0 += 1
                mem64[kptr] = t0

                // 3. Diffuse initial entropy across full 256-bit key + nonce via one ChaCha20 block
                addr_stack @a0, frame.tmp_blk
                invoke chacha20_block

                addr @kptr, rng_key
                addr_stack @a0, frame.tmp_blk
                idx = 0
                while idx <u 32 do
                    t0 = mem64[kptr + idx]
                    t1 = mem64[a0 + idx]
                    t0 ^= t1
                    mem64[kptr + idx] = t0
                    idx += 8
                end
                addr @kptr, rng_nonce
                t0 = mem64[kptr]
                t1 = mem64[a0 + 32]
                t0 ^= t1
                mem64[kptr] = t0

                addr @kptr, rng_counter
                t0 = mem64[kptr]
                t0 += 1
                mem64[kptr] = t0

                // Scrub temporary diffusion block on stack
                t0 = 0
                idx = 0
                while idx <u 64 do
                    mem64[a0 + idx] = t0
                    idx += 8
                end

                // Mark CSPRNG seeded
                caps |= RNG_CAP_SEEDED
                addr @kptr, rng_hw_caps
                mem32[kptr] = caps:32

                a0 := saved
                invoke rng_lock_release
                r0 := caps
            end
            ret
        end

    // rng_mix_seed(arg0=seed_ptr, arg1=seed_len)
    // XOR-mixes external entropy (e.g. VirtIO-RNG bytes) into ChaCha20 key under IRQ-safe atomic spinlock.
    align 4
    contract rng_mix_seed
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.t0, abi.t1, flags
        stack_max 64
        stack_net 0
    end
    rng_mix_seed:
        do
            let in_ptr @ abi.arg0, in_len @ abi.arg1
            let sptr @ abi.s0, slen @ abi.s1, saved @ abi.s2
            let a0 @ abi.arg0, kptr @ abi.arg1, i @ abi.arg2, idx @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_ptr == 0 then
                ret
            end
            if in_len == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                sptr = in_ptr
                slen = in_len

                invoke rng_lock_acquire
                saved := r0

                addr @kptr, rng_key
                i = 0
                while i <u slen do
                    t0 = mem8[sptr + i]
                    idx = i
                    idx &= 31
                    t1 = mem8[kptr + idx]
                    t1 ^= t0
                    mem8[kptr + idx] = t1
                    i += 1
                end

                invoke rng_read_cycle_counter
                r0 ^= slen
                addr @kptr, rng_nonce
                t0 = mem64[kptr]
                t0 ^= r0
                mem64[kptr] = t0

                addr @kptr, rng_counter
                t0 = mem64[kptr]
                t0 += 1
                mem64[kptr] = t0

                addr @kptr, rng_hw_caps
                t0:32 = mem32[kptr]
                t0 |= RNG_CAP_SEEDED
                mem32[kptr] = t0:32

                a0 := saved
                invoke rng_lock_release
            end
            ret
        end

    // rng_fill_bytes(arg0=dst_va, arg1=len, arg2=mono_now_ns) -> ret0=OK or ERR_INVAL
    // Under IRQ-safe spinlock, refreshes 64 bits from HW RDRAND/RNDR + monotonic counter,
    // generates 64-byte ChaCha20 keystream blocks, copies len bytes, advances counter, and scrubs local block.
    align 4
if_arch aarch64
    contract rng_fill_bytes
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, x6, abi.ret0, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
elseif_arch x86
    contract rng_fill_bytes
        inputs    abi.arg0, abi.arg1, abi.arg2
        outputs   abi.ret0
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
        stack_max 352
        stack_net 0
    end
end
    rng_fill_bytes:
        do
            let in_dst @ abi.arg0, in_len @ abi.arg1, in_mono @ abi.arg2
            let dst @ abi.s0, rem @ abi.s1, mono @ abi.s2, saved @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if in_len == 0 then
                r0 = err.OK
                ret
            end
            if in_dst == 0 then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(blk: u8[64]), align 16
                dst = in_dst
                rem = in_len
                mono = in_mono

                invoke rng_lock_acquire
                saved := r0

                // Refresh 64 bits of entropy into CSPRNG state without fallback self-cancellation:
                // mix (cycle_cnt, domain_const, mono_now_ns, rtc_boot_epoch_ns) via SplitMix64,
                // and fold HW RDRAND/RNDR only when hardware RNG is actually present.
                invoke rng_read_cycle_counter
                a0 := r0
                movi @t0, RNG_DOMAIN_FILL
                a0 ^= t0
                invoke rng_splitmix64
                a0 := r0
                a0 ^= mono
                addr @a1, rtc_valid
                t0:32 = mem32[a1]
                if t0:32 ~= 0 then
                    addr @a1, rtc_boot_epoch_ns
                    t0 = mem64[a1]
                    a0 += t0
                end
                invoke rng_splitmix64
                addr @a1, rng_hw_caps
                t0:32 = mem32[a1]
                t0 &= (RNG_CAP_HW_RAND | RNG_CAP_RDSEED)
                if t0 ~= 0 then
                    mem64[stack + frame.blk + 0] = r0
                    a0 = 0                              // RDRAND / RNDR fast path
                    invoke rng_hw_sample64
                    t1 = mem64[stack + frame.blk + 0]
                    a0 := r0
                    a0 ^= t1
                    invoke rng_splitmix64
                end

                addr @a1, rng_nonce
                t0 = mem64[a1]
                t0 ^= r0
                mem64[a1] = t0

                addr @a1, rng_counter
                t0 = mem64[a1]
                t0 += 1
                mem64[a1] = t0

                // Emit 64-byte ChaCha20 keystream blocks until len bytes filled
                while rem ~= 0 do
                    addr_stack @a0, frame.blk
                    invoke chacha20_block

                    addr @a1, rng_counter
                    t0 = mem64[a1]
                    t0 += 1
                    mem64[a1] = t0

                    a2 = rem
                    if a2 >u 64 then
                        a2 = 64
                    end
                    addr_stack @a0, frame.blk
                    a1 = 0
                    while a1 <u a2 do
                        t0 = mem8[a0 + a1]
                        mem8[dst + a1] = t0
                        a1 += 1
                    end
                    dst += a2
                    rem -= a2
                end

                // Fast-key-erasure rekeying (backtracking resistance): generate one extra ChaCha20 block,
                // increment rng_counter, and overwrite rng_key[0..31] with its first 32 bytes.
                addr_stack @a0, frame.blk
                invoke chacha20_block

                addr @a1, rng_counter
                t0 = mem64[a1]
                t0 += 1
                mem64[a1] = t0

                addr @a1, rng_key
                addr_stack @a0, frame.blk
                a2 = 0
                while a2 <u 32 do
                    t0 = mem64[a0 + a2]
                    mem64[a1 + a2] = t0
                    a2 += 8
                end

                // Scrub local 64-byte keystream/rekey block before returning
                addr_stack @a0, frame.blk
                t0 = 0
                a1 = 0
                while a1 <u 64 do
                    mem64[a0 + a1] = t0
                    a1 += 8
                end

                a0 := saved
                invoke rng_lock_release
                r0 = err.OK
            end
            ret
        end

    // rng_hw_caps_get() -> ret0=hw_flags (bit0=RDRAND/RNDR, bit1=RDSEED, bit2=CSPRNG seeded)
    align 4
    contract rng_hw_caps_get
        inputs    none
        outputs   abi.ret0
        clobbers  abi.ret0
        stack_max 0
        stack_net 0
    end
    rng_hw_caps_get:
        do
            let r0 @ abi.ret0
            addr @r0, rng_hw_caps
            r0:32 = mem32[r0]
            ret
        end
end
