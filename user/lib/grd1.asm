// user/lib/grd1.asm — Shared Dual-Arch GRD1 Archive Probe & Lookup Library (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `// hydro: function` annotated.
//
// Namespace-local plain-English API (`import "user/lib/grd1.asm" as grd1`):
//   grd1.probe(base_ptr, mapped_len, out_data_ptr, out_data_len) -> 1 valid / 0 invalid
//   grd1.find(grd_ptr, grd_len, name_ptr, name_len, out_ptr, out_len) -> 1 found / 0 not found

import "l0/sys_types.asm" as st
import "std/str.asm" as str

if_arch x86
    bits 64
end

GRD1_MAX_BYTES = 67108864                       // 64 MiB sanity cap

// ---- Machine-Checked Contracts ----

// hydro: function probe(base_ptr: *const u8, mapped_len: u64, out_data_ptr: *u64, out_data_len: *u64): u64
contract probe
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function find(grd_ptr: *const u8, grd_len: u64, name_ptr: *const u8, name_len: u64, out_ptr: *u64, out_len: *u64): u64
contract find
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

region text, align=16

    // probe(base_ptr, mapped_len, out_data_ptr, out_data_len) -> 1 if valid GRD1, 0 otherwise
    // Handles both raw GRD1 at +0 and 8-byte u64 length-prefixed GRD1 at +8.
    align 4
    probe:
        do
            let base @ abi.arg0, mlen @ abi.arg1, out_p @ abi.arg2, out_l @ abi.arg3
            let total @ abi.arg4, max_b @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = 0
            if out_p ~= 0 then
                mem64[out_p] = t0
            end
            if out_l ~= 0 then
                mem64[out_l] = t0
            end
            if base == 0 then
                r0 = 0
                ret
            end
            if mlen <u st.Grd1Header.SIZE then
                r0 = 0
                ret
            end

            movi @max_b, GRD1_MAX_BYTES

            // 1. Raw GRD1 header at offset +0
            t0:32 = mem32[base + st.Grd1Header.magic]
            movi @t1, st.GRD1_MAGIC
            if t0:32 == t1:32 then
                t0:32 = mem32[base + st.Grd1Header.version]
                if t0:32 == 1 then
                    total = mem64[base + st.Grd1Header.total_bytes]
                    if total >=u st.Grd1Header.SIZE then
                        if total <=u max_b then
                            if out_p ~= 0 then
                                mem64[out_p] = base
                            end
                            if out_l ~= 0 then
                                mem64[out_l] = total
                            end
                            r0 = 1
                            ret
                        end
                    end
                end
                r0 = 0
                ret
            end

            // 2. 8-byte u64 length-prefixed GRD1 header at offset +8
            if mlen <u 8 + st.Grd1Header.SIZE then
                r0 = 0
                ret
            end
            t0:32 = mem32[base + 8 + st.Grd1Header.magic]
            movi @t1, st.GRD1_MAGIC
            if t0:32 ~= t1:32 then
                r0 = 0
                ret
            end
            t0:32 = mem32[base + 8 + st.Grd1Header.version]
            if t0:32 ~= 1 then
                r0 = 0
                ret
            end

            total = mem64[base + 0]
            if total <u st.Grd1Header.SIZE then
                total = mem64[base + 8 + st.Grd1Header.total_bytes]
            elseif total >u max_b then
                total = mem64[base + 8 + st.Grd1Header.total_bytes]
            end
            if total <u st.Grd1Header.SIZE then
                r0 = 0
                ret
            end
            if total >u max_b then
                r0 = 0
                ret
            end

            t0 := base
            t0 += 8
            if out_p ~= 0 then
                mem64[out_p] = t0
            end
            if out_l ~= 0 then
                mem64[out_l] = total
            end
            r0 = 1
            ret
        end

    // find(grd_ptr, grd_len, name_ptr, name_len, out_ptr, out_len) -> 1 found, 0 not found
    // Searches GRD1 archive table using std/str.span_eq with full overflow-safe bounds checks.
    align 4
    find:
        do
            let grd_p @ abi.s0, grd_l @ abi.s1, nm_p @ abi.s2, nm_l @ abi.s3, ecnt @ abi.s4, eoff @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            t0 = 0
            if a4 ~= 0 then
                mem64[a4] = t0
            end
            if a5 ~= 0 then
                mem64[a5] = t0
            end
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a2 == 0 then
                r0 = 0
                ret
            end
            if a1 <u st.Grd1Header.SIZE then
                r0 = 0
                ret
            end
            if a3 == 0 then
                r0 = 0
                ret
            end
            if a3 >u 32 then
                r0 = 0
                ret
            end

            t0:32 = mem32[a0 + st.Grd1Header.magic]
            movi @t1, st.GRD1_MAGIC
            if t0:32 ~= t1:32 then
                r0 = 0
                ret
            end
            t0:32 = mem32[a0 + st.Grd1Header.version]
            if t0:32 ~= 1 then
                r0 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(out_p: u64, out_l: u64, idx: u64), align 16
                grd_p := a0
                grd_l := a1
                nm_p := a2
                nm_l := a3
                mem64[stack + frame.out_p] = a4
                mem64[stack + frame.out_l] = a5

                ecnt:32 = mem32[grd_p + st.Grd1Header.entry_count]
                eoff = st.Grd1Header.SIZE
                t0 = 0
                mem64[stack + frame.idx] = t0

                while t0 <u ecnt do
                    // Overflow-safe check that full Grd1Entry fits inside grd_l
                    t1 := grd_l
                    t1 -= eoff
                    if t1 <u st.Grd1Entry.SIZE then
                        break
                    end

                    // Compute NUL-terminated length of ent.name[0..32)
                    a0 := grd_p
                    a0 += eoff
                    a1 = 0
                    while a1 <u 32 do
                        t1 = mem8[a0 + a1]
                        if t1 == 0 then
                            break
                        end
                        a1 += 1
                    end

                    a2 := nm_p
                    a3 := nm_l
                    invoke str.span_eq
                    if r0 ~= 0 then
                        t0 := grd_p
                        t0 += eoff
                        a0 = mem64[t0 + st.Grd1Entry.data_off]
                        a1 = mem64[t0 + st.Grd1Entry.data_size]
                        if a0 <=u grd_l then
                            t1 := grd_l
                            t1 -= a0
                            if a1 <=u t1 then
                                a0 += grd_p
                                t0 = mem64[stack + frame.out_p]
                                if t0 ~= 0 then
                                    mem64[t0] = a0
                                end
                                t0 = mem64[stack + frame.out_l]
                                if t0 ~= 0 then
                                    mem64[t0] = a1
                                end
                                r0 = 1
                                goto .done
                            end
                        end
                        r0 = 0
                        goto .done
                    end

                    eoff += st.Grd1Entry.SIZE
                    t0 = mem64[stack + frame.idx]
                    t0 += 1
                    mem64[stack + frame.idx] = t0
                end
                r0 = 0
            .done:
            end
            ret
        end
end
