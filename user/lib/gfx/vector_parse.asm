// user/lib/gfx/vector_parse.asm — GVP2 Binary Pack Lookup & Strict GVEC v1 Parser/Validator/Executor
// Dependencies: std/enc/codec.asm, std/gfx/png.asm, std/compress/deflate.asm, std/gfx/blit.asm,
//               user/lib/gfx/math.asm, user/lib/gfx/color.asm, user/lib/gfx/vector_rast.asm
// Pure dual-arch (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`), 0 bytes emitted on import.
// Regions: rodata, text

import "std/enc/codec.asm" as codec
import "std/gfx/png.asm" as png
import "std/compress/deflate.asm" as deflate
import "std/gfx/blit.asm" as blit
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/vector_rast.asm" as rast

if_arch x86
    bits 64
end

// ============================================================================
// Constants & Internal Lexer Structs
// ============================================================================

STREAM_TOP     = 0
STREAM_END     = 1
STREAM_MASK_A  = 2
STREAM_MASK_C  = 3
STREAM_REPLAY  = 4

BLK_TOP        = 0
BLK_LAYER      = 1
BLK_DEFINE     = 2
BLK_DRAW       = 3
BLK_MASK_A     = 4
BLK_MASK_C     = 5

struct BlockFrame, layout=c
    kind:         u32       // +0   BLK_*
    saved_state:  u32       // +4   state_top before block
    saved_push:   u32       // +8   local_push of parent block
    saved_val:    u32       // +12  previous validate_only
    saved_pixels: u64       // +16  parent cur_pixels
    saved_clip:   u64       // +24  parent cur_clip
    saved_wh:     u64       // +32  (cur_h << 32) | cur_w
    saved_oxy:    u64       // +40  (cur_oy << 32) | (cur_ox & 0xFFFFFFFF)
    arena_mark:   u64       // +48  arena_pos to restore on exit
    extra0:       u64       // +56
    extra1:       u64       // +64
    extra2:       u64       // +72
end
assert BlockFrame.SIZE == 80

struct LineScanner, layout=c
    line_ptr: u64           // +0  pointer to start of logical line
    cur_pos:  u64           // +8  current offset within line
    line_len: u64           // +16 byte length of logical line (excluding \r/\n)
    line_no:  u32           // +24 1-based line number
    _pad:     u32           // +28
end
assert LineScanner.SIZE == 32

struct TokenSpan, layout=c
    ptr: u64                // +0
    len: u32                // +8
    col: u32                // +12 1-based column
end
assert TokenSpan.SIZE == 16

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract pack_find_impl
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract check_utf8_and_crlf
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract lex_next_tok
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract lex_next_line
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract lex_expect_eol
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract tok_eq
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract parse_ident
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract parse_number
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract parse_color
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract def_find
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract def_add
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract parse_paint
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract _parse_num_arg
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract parse_path_block
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1600
    stack_net 0
end

contract parse_gradient_block
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end

contract parse_raster_block
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1024
    stack_net 0
end

contract _composite_temp_surface
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

contract _get_ctm_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _validate_s3
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 8192
    stack_net 0
end

contract _validate_s2
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 11264
    stack_net 0
end

contract parse_stream
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 4608
    stack_net 0
end

contract parse_document
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 5120
    stack_net 0
end

contract validate_doc
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 15360
    stack_net 0
end

contract render_doc
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 6144
    stack_net 0
end

// ============================================================================
// Read-Only Keyword Table
// ============================================================================

region rodata, align=8
kw_gvec:        byte "gvec"
kw_1:           byte "1"
kw_canvas:      byte "canvas"
kw_end:         byte "end"
kw_none:        byte "none"
kw_current:     byte "current"
kw_fill:        byte "fill"
kw_stroke:      byte "stroke"
kw_width:       byte "width"
kw_cap:         byte "cap"
kw_butt:        byte "butt"
kw_round:       byte "round"
kw_square:      byte "square"
kw_join:        byte "join"
kw_miter:       byte "miter"
kw_bevel:       byte "bevel"
kw_dash:        byte "dash"
kw_winding:     byte "winding"
kw_nonzero:     byte "nonzero"
kw_evenodd:     byte "evenodd"
kw_opacity:     byte "opacity"
kw_rect:        byte "rect"
kw_roundrect:   byte "roundrect"
kw_squircle:    byte "squircle"
kw_circle:      byte "circle"
kw_ellipse:     byte "ellipse"
kw_polygon:     byte "polygon"
kw_path:        byte "path"
kw_move:        byte "move"
kw_line:        byte "line"
kw_quad:        byte "quad"
kw_cubic:       byte "cubic"
kw_arc:         byte "arc"
kw_close:       byte "close"
kw_translate:   byte "translate"
kw_rotate:      byte "rotate"
kw_scale:       byte "scale"
kw_matrix:      byte "matrix"
kw_push:        byte "push"
kw_pop:         byte "pop"
kw_linear:      byte "linear"
kw_radial:      byte "radial"
kw_conic:       byte "conic"
kw_space:       byte "space"
kw_srgb:        byte "srgb"
kw_stop:        byte "stop"
kw_clip:        byte "clip"
kw_unclip:      byte "unclip"
kw_layer:       byte "layer"
kw_define:      byte "define"
kw_draw:        byte "draw"
kw_shadow:      byte "shadow"
kw_blur:        byte "blur"
kw_blend:       byte "blend"
kw_src_over:    byte "source-over"
kw_multiply:    byte "multiply"
kw_screen:      byte "screen"
kw_mask:        byte "mask"
kw_content:     byte "content"
kw_raster:      byte "raster"
kw_png:         byte "png"
kw_image:       byte "image"
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// pack_find_impl(pack_ptr, pack_len, name_ptr, name_len, out_entry) -> err: u64
// Exact O(log N) binary search over GVP2 archive matching tools/mkicons.py byte-for-byte.
pack_find_impl:
    do
        let pk_in @ abi.arg0, pklen_in @ abi.arg1, nm_in @ abi.arg2, nmlen_in @ abi.arg3, out_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if pk_in == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end
        if nm_in == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end
        if nmlen_in == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end
        if out_in == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end
        if pklen_in <u 32 then
            r0 = rast.ERR_SYNTAX
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pk: u64, pklen: u64, nm: u64, nmlen: u64, out_e: u64, cnt: u64, str_off: u64, str_len: u64, pay_off: u64, tot_b: u64, lo: u64, hi: u64, mid: u64, ent: u64), align 16
            let e_str @ abi.s0, e_len @ abi.s1, cmp_i @ abi.s2, cmp_min @ abi.s3, ch0 @ abi.s4, ch1 @ abi.s5

            mem64[stack + frame.pk] = pk_in
            mem64[stack + frame.pklen] = pklen_in
            mem64[stack + frame.nm] = nm_in
            mem64[stack + frame.nmlen] = nmlen_in
            mem64[stack + frame.out_e] = out_in

            // Validate GVP2 header magic ("GVP2" = 0x32505647 LE) & version == 1
            a0 := pk_in
            a1 = 0
            invoke math.read_le32_u
            movi @t0, 0x32505647
            if r0:32 ~= t0:32 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end

            a0 = mem64[stack + frame.pk]
            a1 = 4
            invoke math.read_le16_u
            if r0 ~= 1 then
                r0 = rast.ERR_UNSUPPORTED
                goto .done
            end

            // Read entry_count (+8), strings_off (+12), strings_len (+16), payloads_off (+20), total_bytes (+24)
            a0 = mem64[stack + frame.pk]
            a1 = 8
            invoke math.read_le32_u
            mem64[stack + frame.cnt] = r0

            a0 = mem64[stack + frame.pk]
            a1 = 12
            invoke math.read_le32_u
            mem64[stack + frame.str_off] = r0

            a0 = mem64[stack + frame.pk]
            a1 = 16
            invoke math.read_le32_u
            mem64[stack + frame.str_len] = r0

            a0 = mem64[stack + frame.pk]
            a1 = 20
            invoke math.read_le32_u
            mem64[stack + frame.pay_off] = r0

            a0 = mem64[stack + frame.pk]
            a1 = 24
            invoke math.read_le32_u
            mem64[stack + frame.tot_b] = r0

            // Bounds-check all header offsets
            t0 = mem64[stack + frame.pklen]
            if r0 >u t0 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end
            if r0 <u 32 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end

            // 32 + cnt * 24 <= str_off
            t0 = mem64[stack + frame.cnt]
            t1 = 24
            t0 *= t1
            t0 += 32
            t1 = mem64[stack + frame.str_off]
            if t0 >u t1 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end

            // str_off + str_len <= pay_off <= tot_b
            t0 = mem64[stack + frame.str_len]
            t0 += t1
            if t0 <u t1 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end
            t1 = mem64[stack + frame.pay_off]
            if t0 >u t1 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end
            t0 = mem64[stack + frame.tot_b]
            if t1 >u t0 then
                r0 = rast.ERR_SYNTAX
                goto .done
            end

            // Binary search [lo=0, hi=cnt)
            t0 = 0
            mem64[stack + frame.lo] = t0
            t1 = mem64[stack + frame.cnt]
            mem64[stack + frame.hi] = t1

            while t0 <u t1 do
                // mid = lo + ((hi - lo) >> 1)
                a0 := t1
                a0 -= t0
                a0 >>= 1
                a0 += t0
                mem64[stack + frame.mid] = a0

                // ent = pk + 32 + mid * 24
                a1 = 24
                a0 *= a1
                a0 += 32
                t0 = mem64[stack + frame.pk]
                a0 += t0
                mem64[stack + frame.ent] = a0

                // name_off (+0: u32), name_len (+4: u16)
                a1 = 0
                invoke math.read_le32_u
                e_str := r0
                a0 = mem64[stack + frame.ent]
                a1 = 4
                invoke math.read_le16_u
                e_len := r0

                // Bounds check name_off + name_len <= str_len
                t0 := e_str
                t0 += e_len
                if t0 <u e_str then
                    r0 = rast.ERR_SYNTAX
                    goto .done
                end
                t1 = mem64[stack + frame.str_len]
                if t0 >u t1 then
                    r0 = rast.ERR_SYNTAX
                    goto .done
                end

                t0 = mem64[stack + frame.pk]
                t1 = mem64[stack + frame.str_off]
                e_str += t0
                e_str += t1

                // Lexicographical compare e_str[0..e_len) vs nm[0..nmlen)
                cmp_min := e_len
                t0 = mem64[stack + frame.nmlen]
                if t0 <u cmp_min then
                    cmp_min := t0
                end

                a0 = mem64[stack + frame.nm]
                cmp_i = 0
                ch0 = 0
                ch1 = 0
                while cmp_i <u cmp_min do
                    ch0 = mem8[e_str + cmp_i]
                    ch1 = mem8[a0 + cmp_i]
                    if ch0 ~= ch1 then
                        goto .cmp_done
                    end
                    cmp_i += 1
                end
                // Prefix equal: compare lengths
                ch0 := e_len
                ch1 = mem64[stack + frame.nmlen]

            .cmp_done:
                if ch0 == ch1 then
                    // Match! Validate kind & payload bounds and populate PackEntry
                    a0 = mem64[stack + frame.ent]
                    ch0 = mem8[a0 + 6]          // kind
                    if ch0 ~= rast.PACK_KIND_RAW then
                        if ch0 ~= rast.PACK_KIND_DEFLATE then
                            r0 = rast.ERR_UNSUPPORTED
                            goto .done
                        end
                    end

                    // payload_off (+8: u32), payload_len (+12: u32)
                    a1 = 8
                    invoke math.read_le32_u
                    e_str := r0                 // payload_off
                    a0 = mem64[stack + frame.ent]
                    a1 = 12
                    invoke math.read_le32_u
                    e_len := r0                 // payload_len

                    // Bounds check pay_off + payload_off + payload_len <= tot_b
                    t0 = mem64[stack + frame.pay_off]
                    t1 := t0
                    t1 += e_str
                    if t1 <u t0 then
                        r0 = rast.ERR_SYNTAX
                        goto .done
                    end
                    t0 := t1
                    t0 += e_len
                    if t0 <u t1 then
                        r0 = rast.ERR_SYNTAX
                        goto .done
                    end
                    a0 = mem64[stack + frame.tot_b]
                    if t0 >u a0 then
                        r0 = rast.ERR_SYNTAX
                        goto .done
                    end

                    // Populate out_entry
                    cmp_i = mem64[stack + frame.out_e]
                    t0 = mem64[stack + frame.pk]
                    t1 += t0                    // payload_ptr
                    mem64[cmp_i + rast.PackEntry.payload_ptr] = t1
                    mem32[cmp_i + rast.PackEntry.payload_len] = e_len:32

                    a0 = mem64[stack + frame.ent]
                    a1 = 16
                    invoke math.read_le32_u     // raw_len
                    mem32[cmp_i + rast.PackEntry.raw_len] = r0:32

                    a0 = mem64[stack + frame.ent]
                    t0 = mem8[a0 + 6]           // kind
                    mem8[cmp_i + rast.PackEntry.kind] = t0
                    t0 = mem8[a0 + 7]           // flags
                    mem8[cmp_i + rast.PackEntry.flags] = t0

                    a1 = 20
                    invoke math.read_le16_u     // nominal_size
                    mem16[cmp_i + rast.PackEntry.nominal_size] = r0
                    t0 = 0
                    mem32[cmp_i + rast.PackEntry._pad] = t0:32

                    r0 = rast.ERR_OK
                    goto .done
                elseif ch0 <u ch1 then
                    // entry < target -> lo = mid + 1
                    t0 = mem64[stack + frame.mid]
                    t0 += 1
                    mem64[stack + frame.lo] = t0
                    t1 = mem64[stack + frame.hi]
                else
                    // entry > target -> hi = mid
                    t1 = mem64[stack + frame.mid]
                    mem64[stack + frame.hi] = t1
                    t0 = mem64[stack + frame.lo]
                end
            end

            r0 = rast.ERR_NOT_FOUND
        .done:
        end
        ret
    end

// ============================================================================
// Strict UTF-8 / Line-Ending Pre-Check & Streaming Line Tokenizer
// ============================================================================

// check_utf8_and_crlf(ctx: *RenderCtx) -> ok: u64
// Validates <= MAX_SOURCE_BYTES, rejects UTF-8 BOM, validates UTF-8 via codec.utf8_validate,
// rejects bare CR, and enforces <= MAX_LINE_BYTES per logical line.
check_utf8_and_crlf:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let ctx @ abi.s0, src @ abi.s1, slen @ abi.s2, idx @ abi.s3, ln_no @ abi.s4, ln_len @ abi.s5
            ctx := ctx_in
            src = mem64[ctx + rast.RenderCtx.src_ptr]
            slen = mem64[ctx + rast.RenderCtx.src_len]

            t0 = 1
            mem32[ctx + rast.RenderCtx.line] = t0:32
            mem32[ctx + rast.RenderCtx.col] = t0:32

            movi @t0, rast.MAX_SOURCE_BYTES
            if slen >u t0 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Reject UTF-8 BOM (0xEF 0xBB 0xBF)
            if slen >=u 3 then
                t0 = mem8[src]
                if t0 == 0xEF then
                    t0 = mem8[src + 1]
                    if t0 == 0xBB then
                        t0 = mem8[src + 2]
                        if t0 == 0xBF then
                            a0 := ctx
                            a1 = rast.ERR_SYNTAX
                            invoke rast.set_error
                            r0 = 0
                            goto .done
                        end
                    end
                end
            end

            // Strict RFC 3629 UTF-8 validation (reusing std/enc/codec.asm!)
            a0 := src
            a1 := slen
            invoke codec.utf8_validate
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Scan for bare CR and line byte length > MAX_LINE_BYTES
            idx = 0
            ln_no = 1
            ln_len = 0
            while idx <u slen do
                t0 = mem8[src + idx]
                if t0 == 13 then                // '\r'
                    // Must be immediately followed by '\n'
                    t1 := idx
                    t1 += 1
                    if t1 >=u slen then
                        mem32[ctx + rast.RenderCtx.line] = ln_no:32
                        t1 := ln_len
                        t1 += 1
                        mem32[ctx + rast.RenderCtx.col] = t1:32
                        a0 := ctx
                        a1 = rast.ERR_SYNTAX
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    t0 = mem8[src + t1]
                    if t0 ~= 10 then
                        mem32[ctx + rast.RenderCtx.line] = ln_no:32
                        t1 := ln_len
                        t1 += 1
                        mem32[ctx + rast.RenderCtx.col] = t1:32
                        a0 := ctx
                        a1 = rast.ERR_SYNTAX
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    // Valid CRLF: advance past both bytes
                    idx += 2
                    ln_no += 1
                    ln_len = 0
                elseif t0 == 10 then            // '\n'
                    idx += 1
                    ln_no += 1
                    ln_len = 0
                else
                    ln_len += 1
                    movi @t1, rast.MAX_LINE_BYTES
                    if ln_len >u t1 then
                        mem32[ctx + rast.RenderCtx.line] = ln_no:32
                        mem32[ctx + rast.RenderCtx.col] = ln_len:32
                        a0 := ctx
                        a1 = rast.ERR_LIMIT
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    idx += 1
                end
            end

            r0 = 1
        .done:
        end
        ret
    end

// lex_next_tok(ls: *LineScanner, out_tok: *TokenSpan) -> has_tok: u64
// Reads next space/tab-separated token from logical line; stops at `//` ONLY at token boundary!
lex_next_tok:
    do
        let ls @ abi.arg0, out @ abi.arg1
        let ptr @ abi.arg2, cur @ abi.arg3
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        ptr = mem64[ls + LineScanner.line_ptr]
        cur = mem64[ls + LineScanner.cur_pos]
        t1 = mem64[ls + LineScanner.line_len]

        // Skip spaces (0x20) and tabs (0x09)
        while cur <u t1 do
            t0 = mem8[ptr + cur]
            if t0 == 32 then
                cur += 1
            elseif t0 == 9 then
                cur += 1
            else
                goto .tok_start
            end
        end
        mem64[ls + LineScanner.cur_pos] = cur
        r0 = 0
        ret

    .tok_start:
        // Check `//` comment at token boundary
        t0 = mem8[ptr + cur]
        if t0 == 47 then                        // '/'
            t0 := cur
            t0 += 1
            if t0 <u t1 then
                t0 = mem8[ptr + t0]
                if t0 == 47 then
                    mem64[ls + LineScanner.cur_pos] = t1
                    r0 = 0
                    ret
                end
            end
        end

        // Record token start & 1-based column
        t0 := ptr
        t0 += cur
        mem64[out + TokenSpan.ptr] = t0
        t0 := cur
        t0 += 1
        mem32[out + TokenSpan.col] = t0:32

        t0 := cur                               // start offset
        while cur <u t1 do
            r0 = mem8[ptr + cur]
            if r0 == 32 then
                goto .tok_end
            elseif r0 == 9 then
                goto .tok_end
            end
            cur += 1
        end
    .tok_end:
        mem64[ls + LineScanner.cur_pos] = cur
        cur -= t0
        mem32[out + TokenSpan.len] = cur:32
        r0 = 1
        ret
    end

// lex_next_line(ctx: *RenderCtx, ls: *LineScanner) -> has_line: u64
// Advances ctx.pos/ctx.line to next non-blank, non-comment-only logical line and initializes ls.
lex_next_line:
    do
        let ctx_in @ abi.arg0, ls_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(peek_tok: u8[16]), align 16
            let ctx @ abi.s0, ls @ abi.s1, src @ abi.s2, slen @ abi.s3
            ctx := ctx_in
            ls := ls_in
            src = mem64[ctx + rast.RenderCtx.src_ptr]
            slen = mem64[ctx + rast.RenderCtx.src_len]

        .next_ln:
            t0 = mem64[ctx + rast.RenderCtx.pos]
            if t0 >=u slen then
                r0 = 0
                goto .done
            end

            // Find end of logical line (LF or CRLF or EOF)
            t1 := t0
            while t1 <u slen do
                a0 = mem8[src + t1]
                if a0 == 10 then
                    goto .found_eol
                elseif a0 == 13 then
                    goto .found_eol
                end
                t1 += 1
            end

        .found_eol:
            // Line slice is src[t0 .. t1); advance ctx.pos past \r\n or \n
            a0 := src
            a0 += t0
            mem64[ls + LineScanner.line_ptr] = a0
            a1 := t1
            a1 -= t0
            mem64[ls + LineScanner.line_len] = a1
            a0 = 0
            mem64[ls + LineScanner.cur_pos] = a0

            // Current 1-based line number
            a0:32 = mem32[ctx + rast.RenderCtx.line]
            mem32[ls + LineScanner.line_no] = a0:32

            // Advance ctx.pos past EOL
            if t1 <u slen then
                a1 = mem8[src + t1]
                if a1 == 13 then
                    t1 += 2
                else
                    t1 += 1
                end
            end
            mem64[ctx + rast.RenderCtx.pos] = t1
            a0 += 1
            mem32[ctx + rast.RenderCtx.line] = a0:32

            // Peek first token; if line is blank or comment-only, loop!
            a0 := ls
            addr_stack @a1, frame.peek_tok
            invoke lex_next_tok
            if r0 == 0 then
                goto .next_ln
            end

            // Reset cur_pos to 0 and set ctx.line/col to this line's start for error reporting
            t0 = 0
            mem64[ls + LineScanner.cur_pos] = t0
            t0:32 = mem32[ls + LineScanner.line_no]
            mem32[ctx + rast.RenderCtx.line] = t0:32
            t0:32 = mem32[stack + frame.peek_tok + TokenSpan.col]
            mem32[ctx + rast.RenderCtx.col] = t0:32
            r0 = 1
        .done:
        end
        ret
    end

// lex_expect_eol(ctx: *RenderCtx, ls: *LineScanner) -> ok: u64
// Ensures no extra trailing tokens remain on the logical line.
lex_expect_eol:
    do
        let ctx_in @ abi.arg0, ls_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0

        frame save abi.lr, abi.s0, locals(tok: u8[16]), align 16
            let ctx @ abi.s0
            ctx := ctx_in
            a0 := ls_in
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            if r0 ~= 0 then
                t0:32 = mem32[stack + frame.tok + TokenSpan.col]
                mem32[ctx + rast.RenderCtx.col] = t0:32
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
            else
                r0 = 1
            end
        end
        ret
    end

// tok_eq(p0: *const u8, len0: u64, p1: *const u8, len1: u64) -> eq: u64 (1 equal, 0 not)
tok_eq:
    do
        let p0 @ abi.arg0, l0 @ abi.arg1, p1 @ abi.arg2, l1 @ abi.arg3, idx @ abi.arg4
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if l0 ~= l1 then
            r0 = 0
            ret
        end
        idx = 0
        while idx <u l0 do
            t0 = mem8[p0 + idx]
            t1 = mem8[p1 + idx]
            if t0 ~= t1 then
                r0 = 0
                ret
            end
            idx += 1
        end
        r0 = 1
        ret
    end

// parse_ident(ptr: *const u8, len: u64) -> ok: u64
// Spec 13 §4: [A-Za-z][A-Za-z0-9_.-]{0,62} (1..63 bytes ASCII)
parse_ident:
    do
        let ptr @ abi.arg0, len @ abi.arg1, idx @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if len == 0 then
            r0 = 0
            ret
        end
        if len >u 63 then
            r0 = 0
            ret
        end

        // First char must be ASCII letter A-Z or a-z
        t0 = mem8[ptr]
        t1 = 0
        if t0 >=u 65 then
            if t0 <=u 90 then
                t1 = 1
            end
        end
        if t0 >=u 97 then
            if t0 <=u 122 then
                t1 = 1
            end
        end
        if t1 == 0 then
            r0 = 0
            ret
        end

        idx = 1
        while idx <u len do
            t0 = mem8[ptr + idx]
            t1 = 0
            if t0 >=u 65 then
                if t0 <=u 90 then
                    t1 = 1
                end
            end
            if t0 >=u 97 then
                if t0 <=u 122 then
                    t1 = 1
                end
            end
            if t0 >=u 48 then
                if t0 <=u 57 then
                    t1 = 1
                end
            end
            if t0 == 95 then                    // '_'
                t1 = 1
            elseif t0 == 45 then                // '-'
                t1 = 1
            elseif t0 == 46 then                // '.'
                t1 = 1
            end
            if t1 == 0 then
                r0 = 0
                ret
            end
            idx += 1
        end
        r0 = 1
        ret
    end

// parse_number(ctx: *RenderCtx, ptr: *const u8, len: u64) -> (val_q16: i64, ok: u64)
// Spec 13 §4 & §5: `-?[0-9]{1,10}(\.[0-9]{1,6})?`, exact round-to-nearest ties-to-even Q32.16,
// rejects leading '+', exponent, NaN/inf, >10 int digits, >6 frac digits, or |v| > 1048576.
parse_number:
    do
        let ctx_in @ abi.arg0, ptr_in @ abi.arg1, len_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(neg: u64, int_v: u64, frac_v: u64, frac_d: u64, q_val: u64), align 16
            let ctx @ abi.s0, ptr @ abi.s1, len @ abi.s2, idx @ abi.s3, int_d @ abi.s4, ch_v @ abi.s5
            ctx := ctx_in
            ptr := ptr_in
            len := len_in

            if len == 0 then
                goto .syntax_err
            end

            idx = 0
            t0 = 0
            mem64[stack + frame.neg] = t0
            mem64[stack + frame.int_v] = t0
            mem64[stack + frame.frac_v] = t0
            mem64[stack + frame.frac_d] = t0

            // Optional leading '-' (leading '+' is strictly rejected!)
            ch_v = mem8[ptr]
            if ch_v == 45 then                  // '-'
                t0 = 1
                mem64[stack + frame.neg] = t0
                idx = 1
                if idx >=u len then
                    goto .syntax_err
                end
            end

            // Integer digits: 1..10 digits required
            int_d = 0
            t1 = 0                              // int_v accumulator
            while idx <u len do
                ch_v = mem8[ptr + idx]
                if ch_v == 46 then              // '.'
                    goto .parse_frac
                end
                if ch_v <u 48 then
                    goto .syntax_err
                end
                if ch_v >u 57 then
                    goto .syntax_err
                end
                int_d += 1
                if int_d >u 10 then
                    goto .syntax_err
                end
                ch_v -= 48
                a0 = 10
                t1 *= a0
                t1 += ch_v
                idx += 1
            end
            if int_d == 0 then
                goto .syntax_err
            end
            mem64[stack + frame.int_v] = t1
            goto .convert

        .parse_frac:
            if int_d == 0 then
                goto .syntax_err                // reject ".5"
            end
            mem64[stack + frame.int_v] = t1
            idx += 1                            // skip '.'
            if idx >=u len then
                goto .syntax_err                // reject "5."
            end

            t0 = 0                              // frac_d
            t1 = 0                              // frac_v
            while idx <u len do
                ch_v = mem8[ptr + idx]
                if ch_v <u 48 then
                    goto .syntax_err
                end
                if ch_v >u 57 then
                    goto .syntax_err
                end
                t0 += 1
                if t0 >u 6 then
                    goto .syntax_err
                end
                ch_v -= 48
                a0 = 10
                t1 *= a0
                t1 += ch_v
                idx += 1
            end
            // Scale frac_v up to 10^6 (6 decimal places)
            a0 = 10
            while t0 <u 6 do
                t1 *= a0
                t0 += 1
            end
            mem64[stack + frame.frac_v] = t1

        .convert:
            // Domain check: |val| <= 1,048,576 (Spec 13 §11)
            t0 = mem64[stack + frame.int_v]
            t1 = mem64[stack + frame.frac_v]
            movi @a0, 1048576
            if t0 >u a0 then
                goto .range_err
            end
            if t0 == a0 then
                if t1 ~= 0 then
                    goto .range_err
                end
            end

            // Exact ties-to-even conversion of frac_v / 1000000 to Q16:
            //   num = frac_v * 65536; q = num / 1000000; rem = num % 1000000
            a0 := t1
            a0 <<= 16
            movi @a1, 1000000
            invoke math.divide_unsigned_64
            mem64[stack + frame.q_val] = r0

            // Compute rem = (frac_v << 16) - q * 1000000
            movi @t0, 1000000
            t1 := r0
            t1 *= t0
            t0 = mem64[stack + frame.frac_v]
            t0 <<= 16
            t0 -= t1                            // rem in [0, 999999]

            movi @t1, 500000
            if t0 >u t1 then
                r0 += 1
            elseif t0 == t1 then
                t1 := r0
                t1 &= 1
                if t1 ~= 0 then
                    r0 += 1
                end
            end

            t0 = mem64[stack + frame.int_v]
            t0 <<= 16
            t0 += r0

            // Double-check rounded value <= MAX_COORD_Q16
            movi @t1, rast.MAX_COORD_Q16
            if t0 >u t1 then
                goto .range_err
            end

            t1 = mem64[stack + frame.neg]
            if t1 ~= 0 then
                t0 = -t0
            end
            r0 := t0
            r1 = 1
            goto .done

        .range_err:
            a0 := ctx
            a1 = rast.ERR_RANGE
            invoke rast.set_error
            r0 = 0
            r1 = 0
            goto .done

        .syntax_err:
            a0 := ctx
            a1 = rast.ERR_SYNTAX
            invoke rast.set_error
            r0 = 0
            r1 = 0
        .done:
        end
        ret
    end

// parse_color(ptr: *const u8, len: u64) -> (argb: u32, ok: u64)
// Spec 13 §4: `#RRGGBB` or `#RRGGBBAA` (alpha last, case-insensitive hex).
parse_color:
    do
        let ptr @ abi.arg0, len @ abi.arg1, idx @ abi.arg2, acc @ abi.arg3, dig @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if len ~= 7 then
            if len ~= 9 then
                r0 = 0
                r1 = 0
                ret
            end
        end
        t0 = mem8[ptr]
        if t0 ~= 35 then                        // '#'
            r0 = 0
            r1 = 0
            ret
        end

        acc = 0
        idx = 1
        while idx <u len do
            t0 = mem8[ptr + idx]
            if t0 >=u 48 then
                if t0 <=u 57 then
                    dig := t0
                    dig -= 48
                    goto .hex_ok
                end
            end
            if t0 >=u 65 then
                if t0 <=u 70 then
                    dig := t0
                    dig -= 55
                    goto .hex_ok
                end
            end
            if t0 >=u 97 then
                if t0 <=u 102 then
                    dig := t0
                    dig -= 87
                    goto .hex_ok
                end
            end
            r0 = 0
            r1 = 0
            ret
        .hex_ok:
            acc <<= 4
            acc |= dig
            idx += 1
        end

        if len == 7 then
            // #RRGGBB -> 0xFFRRGGBB
            movi @t0, 0xFF000000
            acc |= t0
        else
            // #RRGGBBAA -> 0xAARRGGBB (rotate low byte AA to top byte!)
            t0 := acc
            t0 &= 0xFF
            t0 <<= 24
            acc >>= 8
            acc |= t0
        end
        r0:32 := acc:32
        r1 = 1
        ret
    end

// def_find(ctx: *RenderCtx, name_ptr: *const u8, name_len: u64) -> (idx_or_neg1: i64, kind: u64)
// Looks up a named definition in ctx.defs_ptr (supports both DefEntry[64B] in render mode
// and compact 8-byte entries in validate_only mode).
def_find:
    do
        let ctx_in @ abi.arg0, nm_in @ abi.arg1, nmlen_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let ctx @ abi.s0, nm @ abi.s1, nmlen @ abi.s2, idx @ abi.s3, cnt @ abi.s4, is_val @ abi.s5
            ctx := ctx_in
            nm := nm_in
            nmlen := nmlen_in
            cnt:32 = mem32[ctx + rast.RenderCtx.defs_count]
            t0 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t0 == 0 then
                is_val = 1
            else
                is_val = 0
            end

            idx = 0
            while idx <u cnt do
                if is_val ~= 0 then
                    // Compact 8-byte entry: name_off:u32 (+0), name_len:u16 (+4), kind:u8 (+6)
                    t0 := idx
                    t0 <<= 3
                    t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                    t0 += t1
                    a1 = mem16[t0 + 4]
                    if a1 == nmlen then
                        a0:32 = mem32[t0]
                        t1 = mem64[ctx + rast.RenderCtx.src_ptr]
                        a0 += t1
                        a2 := nm
                        a3 := nmlen
                        invoke tok_eq
                        if r0 ~= 0 then
                            t0 := idx
                            t0 <<= 3
                            t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                            t0 += t1
                            r1 = mem8[t0 + 6]
                            r0 := idx
                            goto .done
                        end
                    end
                else
                    // Full DefEntry (64 bytes)
                    t0 := idx
                    t0 <<= 6
                    t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                    t0 += t1
                    a1 = mem16[t0 + rast.DefEntry.name_len]
                    if a1 == nmlen then
                        a0:32 = mem32[t0 + rast.DefEntry.name_off]
                        t1 = mem64[ctx + rast.RenderCtx.src_ptr]
                        a0 += t1
                        a2 := nm
                        a3 := nmlen
                        invoke tok_eq
                        if r0 ~= 0 then
                            t0 := idx
                            t0 <<= 6
                            t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                            t0 += t1
                            r1 = mem8[t0 + rast.DefEntry.kind]
                            r0 := idx
                            goto .done
                        end
                    end
                end
                idx += 1
            end

            r0 = -1
            r1 = 0
        .done:
        end
        ret
    end

// def_add(ctx: *RenderCtx, name_ptr: *const u8, name_len: u64, kind: u64) -> idx_or_neg1: i64
// Validates identifier syntax, rejects duplicates and > MAX_DEFS, appends entry and returns index.
def_add:
    do
        let ctx_in @ abi.arg0, nm_in @ abi.arg1, nmlen_in @ abi.arg2, kind_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            let ctx @ abi.s0, nm @ abi.s1, nmlen @ abi.s2, knd @ abi.s3
            ctx := ctx_in
            nm := nm_in
            nmlen := nmlen_in
            knd := kind_in

            a0 := nm
            a1 := nmlen
            invoke parse_ident
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = -1
                goto .done
            end

            // Reject duplicate name across ALL definition types
            a0 := ctx
            a1 := nm
            a2 := nmlen
            invoke def_find
            if r0 >=s 0 then
                a0 := ctx
                a1 = rast.ERR_INVALID_REF
                invoke rast.set_error
                r0 = -1
                goto .done
            end

            t0:32 = mem32[ctx + rast.RenderCtx.defs_count]
            movi @t1, rast.MAX_DEFS
            if t0 >=u t1 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = -1
                goto .done
            end
            t1:32 = mem32[ctx + rast.RenderCtx.defs_cap]
            if t0 >=u t1 then
                a0 := ctx
                a1 = rast.ERR_OUT_OF_MEMORY
                invoke rast.set_error
                r0 = -1
                goto .done
            end

            a0 := nm
            t1 = mem64[ctx + rast.RenderCtx.src_ptr]
            a0 -= t1                            // name_off relative to src_ptr

            t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t1 == 0 then
                a1 := t0
                a1 <<= 3
                t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                a1 += t1
                mem32[a1 + 0] = a0:32
                mem16[a1 + 4] = nmlen
                mem8[a1 + 6] = knd
                t1 = 0
                mem8[a1 + 7] = t1
            else
                a1 := t0
                a1 <<= 6
                t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                a1 += t1
                // Zero 64-byte DefEntry first
                t1 = 0
                mem64[a1 + 0] = t1
                mem64[a1 + 8] = t1
                mem64[a1 + 16] = t1
                mem64[a1 + 24] = t1
                mem64[a1 + 32] = t1
                mem64[a1 + 40] = t1
                mem64[a1 + 48] = t1
                mem64[a1 + 56] = t1

                mem32[a1 + rast.DefEntry.name_off] = a0:32
                mem16[a1 + rast.DefEntry.name_len] = nmlen
                mem8[a1 + rast.DefEntry.kind] = knd
            end

            t1 := t0
            t1 += 1
            mem32[ctx + rast.RenderCtx.defs_count] = t1:32
            r0 := t0
        .done:
        end
        ret
    end

// parse_paint(ctx: *RenderCtx, ptr: *const u8, len: u64, out_kv: *u64) -> ok: u64
// Parses paint token (`none`, `current`, `#hex`, `@grad`). Writes kind:u32 at out_kv+0 and val:u32 at out_kv+4.
parse_paint:
    do
        let ctx_in @ abi.arg0, ptr_in @ abi.arg1, len_in @ abi.arg2, out_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            let ctx @ abi.s0, ptr @ abi.s1, len @ abi.s2, out @ abi.s3
            ctx := ctx_in
            ptr := ptr_in
            len := len_in
            out := out_in

            if len == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Check `none`
            a0 := ptr
            a1 := len
            addr @a2, kw_none
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                t0 = rast.PAINT_NONE
                mem32[out + 0] = t0:32
                t0 = 0
                mem32[out + 4] = t0:32
                r0 = 1
                goto .done
            end

            // Check `current`
            a0 := ptr
            a1 := len
            addr @a2, kw_current
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                t0 = rast.PAINT_CURRENT
                mem32[out + 0] = t0:32
                t0 = 0
                mem32[out + 4] = t0:32
                r0 = 1
                goto .done
            end

            // Check `@gradient`
            t0 = mem8[ptr]
            if t0 == 64 then                    // '@'
                a0 := ptr
                a0 += 1
                a1 := len
                a1 -= 1
                invoke parse_ident
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_INVALID_REF
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                a0 := ctx
                a1 := ptr
                a1 += 1
                a2 := len
                a2 -= 1
                invoke def_find
                if r0 <s 0 then
                    a0 := ctx
                    a1 = rast.ERR_INVALID_REF
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                if r1 ~= rast.DEF_GRAD then
                    a0 := ctx
                    a1 = rast.ERR_INVALID_REF
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                t0 = rast.PAINT_GRAD
                mem32[out + 0] = t0:32
                mem32[out + 4] = r0:32
                r0 = 1
                goto .done
            end

            // Check `#hex`
            if t0 == 35 then                    // '#'
                a0 := ptr
                a1 := len
                invoke parse_color
                if r1 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_SYNTAX
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                t0 = rast.PAINT_SOLID
                mem32[out + 0] = t0:32
                mem32[out + 4] = r0:32
                r0 = 1
                goto .done
            end

            a0 := ctx
            a1 = rast.ERR_SYNTAX
            invoke rast.set_error
            r0 = 0
        .done:
        end
        ret
    end

// _parse_num_arg(ctx: *RenderCtx, ls: *LineScanner, out_q16: *i64) -> ok: u64
// Reads next token from ls, updates ctx.col, parses Q32.16 number into *out_q16.
_parse_num_arg:
    do
        let ctx_in @ abi.arg0, ls_in @ abi.arg1, out_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, locals(tok: u8[16]), align 16
            let ctx @ abi.s0, out @ abi.s1
            ctx := ctx_in
            out := out_in

            a0 := ls_in
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            t0:32 = mem32[stack + frame.tok + TokenSpan.col]
            mem32[ctx + rast.RenderCtx.col] = t0:32

            a0 := ctx
            a1 = mem64[stack + frame.tok + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok + TokenSpan.len]
            invoke parse_number
            if r1 == 0 then
                r0 = 0
                goto .done
            end
            mem64[out] = r0
            r0 = 1
        .done:
        end
        ret
    end

// ============================================================================
// Block Parsers: Path, Gradient, Raster
// ============================================================================

// parse_path_block(ctx: *RenderCtx, is_clip: u64) -> ok: u64
// Spec 13 §6.1: move/M/m, line/L/l, quad/Q/q, cubic/C/c, arc/A/a, close/Z/z, end.
parse_path_block:
    do
        let ctx_in @ abi.arg0, clip_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ls: u8[32], tok: u8[16], cargs: u8[48], aargs: u8[48], st_ptr: u64, is_val: u64, started: u64, closed: u64, cur_x: i64, cur_y: i64, sub_x: i64, sub_y: i64, is_rel: u64, multi: u64, first_tup: u64, p1x: i64, p1y: i64, p2x: i64, p2y: i64, p3x: i64, p3y: i64, a_rx: i64, a_ry: i64, a_rot: i64, a_lg: u64, a_sw: u64), align 16
            let ctx @ abi.s0, op_p @ abi.s1, op_l @ abi.s2, c0 @ abi.s3, val_x @ abi.s4, val_y @ abi.s5
            ctx := ctx_in

            t0:32 = mem32[ctx + rast.RenderCtx.validate_only]
            mem64[stack + frame.is_val] = t0

            // Active state/CTM pointer (48B stride in validate_only, 416B stride in render)
            a0 := ctx
            invoke _get_ctm_ptr
            mem64[stack + frame.st_ptr] = r0

            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                a0 := ctx
                invoke rast.shape_begin
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_RANGE
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            t0 = 0
            mem64[stack + frame.started] = t0
            mem64[stack + frame.closed] = t0
            mem64[stack + frame.cur_x] = t0
            mem64[stack + frame.cur_y] = t0
            mem64[stack + frame.sub_x] = t0
            mem64[stack + frame.sub_y] = t0

        .ploop:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_next_line
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_UNBALANCED
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            op_p = mem64[stack + frame.tok + TokenSpan.ptr]
            op_l:32 = mem32[stack + frame.tok + TokenSpan.len]
            c0 = mem8[op_p]

            // Check `end`
            a0 := op_p
            a1 := op_l
            addr @a2, kw_end
            a3 = 3
            invoke tok_eq
            if r0 ~= 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                t0 = mem64[stack + frame.started]
                if t0 == 0 then
                    // Empty path block is forbidden (Spec 13 §6.1)
                    a0 := ctx
                    a1 = rast.ERR_SYNTAX
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                r0 = 1
                goto .done
            end

            // Check `move` / `M` / `m`
            t0 = 0
            mem64[stack + frame.is_rel] = t0
            if op_l == 1 then
                if c0 == 77 then                // 'M'
                    goto .do_move
                elseif c0 == 109 then           // 'm'
                    t0 = 1
                    mem64[stack + frame.is_rel] = t0
                    goto .do_move
                end
            else
                a0 := op_p
                a1 := op_l
                addr @a2, kw_move
                a3 = 4
                invoke tok_eq
                if r0 ~= 0 then
                    goto .do_move
                end
            end

            // Check `close` / `Z` / `z`
            if op_l == 1 then
                if c0 == 90 then                // 'Z'
                    goto .do_close
                elseif c0 == 122 then           // 'z'
                    goto .do_close
                end
            else
                a0 := op_p
                a1 := op_l
                addr @a2, kw_close
                a3 = 5
                invoke tok_eq
                if r0 ~= 0 then
                    goto .do_close
                end
            end

            // All other path commands require started == 1 && closed == 0!
            t0 = mem64[stack + frame.started]
            if t0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 = mem64[stack + frame.closed]
            if t0 ~= 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Dispatch line / L / l, quad / Q / q, cubic / C / c, arc / A / a
            t0 = 0
            mem64[stack + frame.is_rel] = t0
            mem64[stack + frame.multi] = t0

            if op_l == 1 then
                t1 = 1
                mem64[stack + frame.multi] = t1
                if c0 == 76 then                // 'L'
                    goto .do_line
                elseif c0 == 108 then           // 'l'
                    mem64[stack + frame.is_rel] = t1
                    goto .do_line
                elseif c0 == 81 then            // 'Q'
                    goto .do_quad
                elseif c0 == 113 then           // 'q'
                    mem64[stack + frame.is_rel] = t1
                    goto .do_quad
                elseif c0 == 67 then            // 'C'
                    goto .do_cubic
                elseif c0 == 99 then            // 'c'
                    mem64[stack + frame.is_rel] = t1
                    goto .do_cubic
                elseif c0 == 65 then            // 'A'
                    goto .do_arc
                elseif c0 == 97 then            // 'a'
                    mem64[stack + frame.is_rel] = t1
                    goto .do_arc
                end
            else
                a0 := op_p
                a1 := op_l
                addr @a2, kw_line
                a3 = 4
                invoke tok_eq
                if r0 ~= 0 then
                    goto .do_line
                end
                a0 := op_p
                a1 := op_l
                addr @a2, kw_quad
                a3 = 4
                invoke tok_eq
                if r0 ~= 0 then
                    goto .do_quad
                end
                a0 := op_p
                a1 := op_l
                addr @a2, kw_cubic
                a3 = 5
                invoke tok_eq
                if r0 ~= 0 then
                    goto .do_cubic
                end
                a0 := op_p
                a1 := op_l
                addr @a2, kw_arc
                a3 = 3
                invoke tok_eq
                if r0 ~= 0 then
                    goto .do_arc
                end
            end

            // Unknown path command
            a0 := ctx
            a1 = rast.ERR_SYNTAX
            invoke rast.set_error
            r0 = 0
            goto .done

        // ---- move / M / m ----
        .do_move:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1x
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            val_x = mem64[stack + frame.p1x]
            val_y = mem64[stack + frame.p1y]
            t0 = mem64[stack + frame.is_rel]
            if t0 ~= 0 then
                t1 = mem64[stack + frame.cur_x]
                val_x += t1
                t1 = mem64[stack + frame.cur_y]
                val_y += t1
            end

            // Check transformed coordinate bounds against active CTM
            a0 = mem64[stack + frame.st_ptr]
            a1 := val_x
            a2 := val_y
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            mem64[stack + frame.cur_x] = val_x
            mem64[stack + frame.cur_y] = val_y
            mem64[stack + frame.sub_x] = val_x
            mem64[stack + frame.sub_y] = val_y
            t0 = 1
            mem64[stack + frame.started] = t0
            t0 = 0
            mem64[stack + frame.closed] = t0

            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                a0 := ctx
                a1 := val_x
                a2 := val_y
                invoke rast.contour_begin
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_OUT_OF_MEMORY
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end
            goto .ploop

        // ---- close / Z / z ----
        .do_close:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.started]
            if t0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 = 1
            mem64[stack + frame.closed] = t0
            t0 = mem64[stack + frame.sub_x]
            mem64[stack + frame.cur_x] = t0
            t0 = mem64[stack + frame.sub_y]
            mem64[stack + frame.cur_y] = t0
            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                a0 := ctx
                invoke rast.contour_close_cur
            end
            goto .ploop

        // ---- line / L / l ----
        .do_line:
            t0 = 1
            mem64[stack + frame.first_tup] = t0
        .line_tup:
            // On repeated tuples for L/l, stop if EOL reached cleanly
            t0 = mem64[stack + frame.first_tup]
            if t0 == 0 then
                addr_stack @a0, frame.ls
                addr_stack @a1, frame.tok
                invoke lex_next_tok
                if r0 == 0 then
                    goto .ploop
                end
                a0 := ctx
                a1 = mem64[stack + frame.tok + TokenSpan.ptr]
                a2:32 = mem32[stack + frame.tok + TokenSpan.len]
                invoke parse_number
                if r1 == 0 then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.p1x] = r0
            else
                a0 := ctx
                addr_stack @a1, frame.ls
                addr_stack @a2, frame.p1x
                invoke _parse_num_arg
                if r0 == 0 then
                    goto .done
                end
            end

            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            // Increment seg_count & check MAX_PATH_SEGMENTS
            t0 = mem64[ctx + rast.RenderCtx.seg_count]
            t0 += 1
            movi @t1, rast.MAX_PATH_SEGMENTS
            if t0 >u t1 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.seg_count] = t0

            val_x = mem64[stack + frame.p1x]
            val_y = mem64[stack + frame.p1y]
            t0 = mem64[stack + frame.is_rel]
            if t0 ~= 0 then
                t1 = mem64[stack + frame.cur_x]
                val_x += t1
                t1 = mem64[stack + frame.cur_y]
                val_y += t1
            end

            a0 = mem64[stack + frame.st_ptr]
            a1 := val_x
            a2 := val_y
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            mem64[stack + frame.cur_x] = val_x
            mem64[stack + frame.cur_y] = val_y

            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                a0 := ctx
                a1 := val_x
                a2 := val_y
                invoke rast.contour_add_pt
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_OUT_OF_MEMORY
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            t0 = mem64[stack + frame.multi]
            if t0 == 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .ploop
            end
            t0 = 0
            mem64[stack + frame.first_tup] = t0
            goto .line_tup

        // ---- quad / Q / q ----
        .do_quad:
            t0 = 1
            mem64[stack + frame.first_tup] = t0
        .quad_tup:
            t0 = mem64[stack + frame.first_tup]
            if t0 == 0 then
                addr_stack @a0, frame.ls
                addr_stack @a1, frame.tok
                invoke lex_next_tok
                if r0 == 0 then
                    goto .ploop
                end
                a0 := ctx
                a1 = mem64[stack + frame.tok + TokenSpan.ptr]
                a2:32 = mem32[stack + frame.tok + TokenSpan.len]
                invoke parse_number
                if r1 == 0 then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.p1x] = r0
            else
                a0 := ctx
                addr_stack @a1, frame.ls
                addr_stack @a2, frame.p1x
                invoke _parse_num_arg
                if r0 == 0 then
                    goto .done
                end
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p2x
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p2y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            t0 = mem64[ctx + rast.RenderCtx.seg_count]
            t0 += 1
            movi @t1, rast.MAX_PATH_SEGMENTS
            if t0 >u t1 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.seg_count] = t0

            t0 = mem64[stack + frame.is_rel]
            if t0 ~= 0 then
                val_x = mem64[stack + frame.cur_x]
                val_y = mem64[stack + frame.cur_y]
                t1 = mem64[stack + frame.p1x]
                t1 += val_x
                mem64[stack + frame.p1x] = t1
                t1 = mem64[stack + frame.p1y]
                t1 += val_y
                mem64[stack + frame.p1y] = t1
                t1 = mem64[stack + frame.p2x]
                t1 += val_x
                mem64[stack + frame.p2x] = t1
                t1 = mem64[stack + frame.p2y]
                t1 += val_y
                mem64[stack + frame.p2y] = t1
            end

            // Check control and end points against CTM
            a0 = mem64[stack + frame.st_ptr]
            a1 = mem64[stack + frame.p1x]
            a2 = mem64[stack + frame.p1y]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 = mem64[stack + frame.st_ptr]
            a1 = mem64[stack + frame.p2x]
            a2 = mem64[stack + frame.p2y]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            t0 = mem64[stack + frame.p2x]
            mem64[stack + frame.cur_x] = t0
            t0 = mem64[stack + frame.p2y]
            mem64[stack + frame.cur_y] = t0

            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                a0 := ctx
                a1 = mem64[stack + frame.p1x]
                a2 = mem64[stack + frame.p1y]
                a3 = mem64[stack + frame.p2x]
                a4 = mem64[stack + frame.p2y]
                invoke rast.flatten_quad
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_OUT_OF_MEMORY
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            t0 = mem64[stack + frame.multi]
            if t0 == 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .ploop
            end
            t0 = 0
            mem64[stack + frame.first_tup] = t0
            goto .quad_tup

        // ---- cubic / C / c ----
        .do_cubic:
            t0 = 1
            mem64[stack + frame.first_tup] = t0
        .cubic_tup:
            t0 = mem64[stack + frame.first_tup]
            if t0 == 0 then
                addr_stack @a0, frame.ls
                addr_stack @a1, frame.tok
                invoke lex_next_tok
                if r0 == 0 then
                    goto .ploop
                end
                a0 := ctx
                a1 = mem64[stack + frame.tok + TokenSpan.ptr]
                a2:32 = mem32[stack + frame.tok + TokenSpan.len]
                invoke parse_number
                if r1 == 0 then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.p1x] = r0
            else
                a0 := ctx
                addr_stack @a1, frame.ls
                addr_stack @a2, frame.p1x
                invoke _parse_num_arg
                if r0 == 0 then
                    goto .done
                end
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p2x
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p2y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p3x
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p3y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            t0 = mem64[ctx + rast.RenderCtx.seg_count]
            t0 += 1
            movi @t1, rast.MAX_PATH_SEGMENTS
            if t0 >u t1 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.seg_count] = t0

            t0 = mem64[stack + frame.is_rel]
            if t0 ~= 0 then
                val_x = mem64[stack + frame.cur_x]
                val_y = mem64[stack + frame.cur_y]
                t1 = mem64[stack + frame.p1x]
                t1 += val_x
                mem64[stack + frame.p1x] = t1
                t1 = mem64[stack + frame.p1y]
                t1 += val_y
                mem64[stack + frame.p1y] = t1
                t1 = mem64[stack + frame.p2x]
                t1 += val_x
                mem64[stack + frame.p2x] = t1
                t1 = mem64[stack + frame.p2y]
                t1 += val_y
                mem64[stack + frame.p2y] = t1
                t1 = mem64[stack + frame.p3x]
                t1 += val_x
                mem64[stack + frame.p3x] = t1
                t1 = mem64[stack + frame.p3y]
                t1 += val_y
                mem64[stack + frame.p3y] = t1
            end

            // Check control and end points against CTM
            a0 = mem64[stack + frame.st_ptr]
            a1 = mem64[stack + frame.p1x]
            a2 = mem64[stack + frame.p1y]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 = mem64[stack + frame.st_ptr]
            a1 = mem64[stack + frame.p2x]
            a2 = mem64[stack + frame.p2y]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 = mem64[stack + frame.st_ptr]
            a1 = mem64[stack + frame.p3x]
            a2 = mem64[stack + frame.p3y]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            t0 = mem64[stack + frame.p3x]
            mem64[stack + frame.cur_x] = t0
            t0 = mem64[stack + frame.p3y]
            mem64[stack + frame.cur_y] = t0

            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                t0 = mem64[stack + frame.p1x]
                mem64[stack + frame.cargs + rast.CubicArgs.c1x] = t0
                t0 = mem64[stack + frame.p1y]
                mem64[stack + frame.cargs + rast.CubicArgs.c1y] = t0
                t0 = mem64[stack + frame.p2x]
                mem64[stack + frame.cargs + rast.CubicArgs.c2x] = t0
                t0 = mem64[stack + frame.p2y]
                mem64[stack + frame.cargs + rast.CubicArgs.c2y] = t0
                t0 = mem64[stack + frame.p3x]
                mem64[stack + frame.cargs + rast.CubicArgs.ex] = t0
                t0 = mem64[stack + frame.p3y]
                mem64[stack + frame.cargs + rast.CubicArgs.ey] = t0
                a0 := ctx
                addr_stack @a1, frame.cargs
                invoke rast.flatten_cubic
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_OUT_OF_MEMORY
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            t0 = mem64[stack + frame.multi]
            if t0 == 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .ploop
            end
            t0 = 0
            mem64[stack + frame.first_tup] = t0
            goto .cubic_tup

        // ---- arc / A / a ----
        .do_arc:
            t0 = 1
            mem64[stack + frame.first_tup] = t0
        .arc_tup:
            t0 = mem64[stack + frame.first_tup]
            if t0 == 0 then
                addr_stack @a0, frame.ls
                addr_stack @a1, frame.tok
                invoke lex_next_tok
                if r0 == 0 then
                    goto .ploop
                end
                a0 := ctx
                a1 = mem64[stack + frame.tok + TokenSpan.ptr]
                a2:32 = mem32[stack + frame.tok + TokenSpan.len]
                invoke parse_number
                if r1 == 0 then
                    r0 = 0
                    goto .done
                end
                mem64[stack + frame.a_rx] = r0
            else
                a0 := ctx
                addr_stack @a1, frame.ls
                addr_stack @a2, frame.a_rx
                invoke _parse_num_arg
                if r0 == 0 then
                    goto .done
                end
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.a_ry
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            // Negative arc radius is invalid (Spec 13 §6.1)
            t0 = mem64[stack + frame.a_rx]
            t1 = mem64[stack + frame.a_ry]
            if t0 <s 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            if t1 <s 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.a_rot
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            // LARGE flag: must be literal "0" or "1"
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0:32 = mem32[stack + frame.tok + TokenSpan.len]
            if t0 ~= 1 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t1 = mem64[stack + frame.tok + TokenSpan.ptr]
            t0 = mem8[t1]
            if t0 == 48 then
                t0 = 0
            elseif t0 == 49 then
                t0 = 1
            else
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[stack + frame.a_lg] = t0

            // SWEEP flag: must be literal "0" or "1"
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0:32 = mem32[stack + frame.tok + TokenSpan.len]
            if t0 ~= 1 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t1 = mem64[stack + frame.tok + TokenSpan.ptr]
            t0 = mem8[t1]
            if t0 == 48 then
                t0 = 0
            elseif t0 == 49 then
                t0 = 1
            else
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[stack + frame.a_sw] = t0

            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1x
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.p1y
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            t0 = mem64[ctx + rast.RenderCtx.seg_count]
            t0 += 1
            movi @t1, rast.MAX_PATH_SEGMENTS
            if t0 >u t1 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.seg_count] = t0

            val_x = mem64[stack + frame.p1x]
            val_y = mem64[stack + frame.p1y]
            t0 = mem64[stack + frame.is_rel]
            if t0 ~= 0 then
                t1 = mem64[stack + frame.cur_x]
                val_x += t1
                t1 = mem64[stack + frame.cur_y]
                val_y += t1
            end

            a0 = mem64[stack + frame.st_ptr]
            a1 := val_x
            a2 := val_y
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            mem64[stack + frame.cur_x] = val_x
            mem64[stack + frame.cur_y] = val_y

            t0 = mem64[stack + frame.is_val]
            if t0 == 0 then
                t0 = mem64[stack + frame.a_rx]
                mem64[stack + frame.aargs + rast.ArcArgs.rx] = t0
                t0 = mem64[stack + frame.a_ry]
                mem64[stack + frame.aargs + rast.ArcArgs.ry] = t0
                t0 = mem64[stack + frame.a_rot]
                mem64[stack + frame.aargs + rast.ArcArgs.rot_deg] = t0
                mem64[stack + frame.aargs + rast.ArcArgs.ex] = val_x
                mem64[stack + frame.aargs + rast.ArcArgs.ey] = val_y
                t0 = mem64[stack + frame.a_lg]
                mem32[stack + frame.aargs + rast.ArcArgs.large] = t0:32
                t0 = mem64[stack + frame.a_sw]
                mem32[stack + frame.aargs + rast.ArcArgs.sweep] = t0:32
                a0 := ctx
                addr_stack @a1, frame.aargs
                invoke rast.flatten_arc
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_OUT_OF_MEMORY
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            t0 = mem64[stack + frame.multi]
            if t0 == 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .ploop
            end
            t0 = 0
            mem64[stack + frame.first_tup] = t0
            goto .arc_tup

        .done:
        end
        ret
    end

// parse_gradient_block(ctx: *RenderCtx, grad_kind: u64, ls: *LineScanner) -> ok: u64
// Parses header args of linear/radial/conic + optional `space srgb` + 2..256 stops + `end`.
parse_gradient_block:
    do
        let ctx_in @ abi.arg0, gk_in @ abi.arg1, ls_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bls: u8[32], tok: u8[16], tok2: u8[16], nm_p: u64, nm_l: u64, p0: i64, p1: i64, p2: i64, p3: i64, subk: u64, first_ln: u64, st_start: u64, st_cnt: u64, prev_off: i64, first_off: i64, cur_off: i64, cur_col: u64, hdr_ln: u64), align 16
            let ctx @ abi.s0, gk @ abi.s1, ls @ abi.s2, is_val @ abi.s3, def_idx @ abi.s4, def_p @ abi.s5
            ctx := ctx_in
            gk := gk_in
            ls := ls_in
            is_val:32 = mem32[ctx + rast.RenderCtx.validate_only]
            t0:32 = mem32[ls + LineScanner.line_no]
            mem64[stack + frame.hdr_ln] = t0

            // Name token
            a0 := ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 = mem64[stack + frame.tok + TokenSpan.ptr]
            mem64[stack + frame.nm_p] = t0
            t0:32 = mem32[stack + frame.tok + TokenSpan.len]
            mem64[stack + frame.nm_l] = t0

            // Parse numeric header parameters
            t0 = 0
            mem64[stack + frame.p3] = t0
            a0 := ctx
            a1 := ls
            addr_stack @a2, frame.p0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            a1 := ls
            addr_stack @a2, frame.p1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            a1 := ls
            addr_stack @a2, frame.p2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            if gk == rast.GRAD_LINEAR then
                a0 := ctx
                a1 := ls
                addr_stack @a2, frame.p3
                invoke _parse_num_arg
                if r0 == 0 then
                    goto .done
                end
            elseif gk == rast.GRAD_RADIAL then
                // Radial radius MUST be positive
                t0 = mem64[stack + frame.p2]
                if t0 <=s 0 then
                    a0 := ctx
                    a1 = rast.ERR_RANGE
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            a0 := ctx
            a1 := ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            // Register name right away (validates ident & uniqueness; gradients can't self-reference anyway)
            a0 := ctx
            a1 = mem64[stack + frame.nm_p]
            a2 = mem64[stack + frame.nm_l]
            a3 = rast.DEF_GRAD
            invoke def_add
            if r0 <s 0 then
                r0 = 0
                goto .done
            end
            def_idx := r0

            mem64[stack + frame.subk] = gk
            t0 = 1
            mem64[stack + frame.first_ln] = t0
            t0 = 0
            mem64[stack + frame.st_cnt] = t0
            t0:32 = mem32[ctx + rast.RenderCtx.stops_count]
            mem64[stack + frame.st_start] = t0
            t0 = -1
            mem64[stack + frame.prev_off] = t0
            mem64[stack + frame.first_off] = t0

        .gloop:
            a0 := ctx
            addr_stack @a1, frame.bls
            invoke lex_next_line
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_UNBALANCED
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            addr_stack @a0, frame.bls
            addr_stack @a1, frame.tok
            invoke lex_next_tok

            // Check `end`
            a0 = mem64[stack + frame.tok + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok + TokenSpan.len]
            addr @a2, kw_end
            a3 = 3
            invoke tok_eq
            if r0 ~= 0 then
                a0 := ctx
                addr_stack @a1, frame.bls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .gfinish
            end

            // Optional `space srgb` ONLY on first line
            t0 = mem64[stack + frame.first_ln]
            if t0 ~= 0 then
                a0 = mem64[stack + frame.tok + TokenSpan.ptr]
                a1:32 = mem32[stack + frame.tok + TokenSpan.len]
                addr @a2, kw_space
                a3 = 5
                invoke tok_eq
                if r0 ~= 0 then
                    addr_stack @a0, frame.bls
                    addr_stack @a1, frame.tok2
                    invoke lex_next_tok
                    if r0 == 0 then
                        a0 := ctx
                        a1 = rast.ERR_SYNTAX
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
                    a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
                    addr @a2, kw_srgb
                    a3 = 4
                    invoke tok_eq
                    if r0 == 0 then
                        a0 := ctx
                        a1 = rast.ERR_UNSUPPORTED
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    a0 := ctx
                    addr_stack @a1, frame.bls
                    invoke lex_expect_eol
                    if r0 == 0 then
                        goto .done
                    end
                    t0 = mem64[stack + frame.subk]
                    t0 |= rast.GRAD_FLAG_SRGB
                    mem64[stack + frame.subk] = t0
                    t0 = 0
                    mem64[stack + frame.first_ln] = t0
                    goto .gloop
                end
            end
            t0 = 0
            mem64[stack + frame.first_ln] = t0

            // Must be `stop OFFSET #COLOR`
            a0 = mem64[stack + frame.tok + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok + TokenSpan.len]
            addr @a2, kw_stop
            a3 = 4
            invoke tok_eq
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            a0 := ctx
            addr_stack @a1, frame.bls
            addr_stack @a2, frame.cur_off
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            // Offset must be in [0, 1] and nondecreasing
            t0 = mem64[stack + frame.cur_off]
            if t0 <s 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            movi @t1, math.FIXED_ONE
            if t0 >s t1 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t1 = mem64[stack + frame.prev_off]
            if t1 >=s 0 then
                if t0 <s t1 then
                    a0 := ctx
                    a1 = rast.ERR_RANGE
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            else
                mem64[stack + frame.first_off] = t0
            end
            mem64[stack + frame.prev_off] = t0

            // Parse #COLOR
            addr_stack @a0, frame.bls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_color
            if r1 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[stack + frame.cur_col] = r0

            a0 := ctx
            addr_stack @a1, frame.bls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            // Check stop count <= MAX_STOPS
            t0 = mem64[stack + frame.st_cnt]
            if t0 >=u rast.MAX_STOPS then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 += 1
            mem64[stack + frame.st_cnt] = t0

            if is_val == 0 then
                t0:32 = mem32[ctx + rast.RenderCtx.stops_count]
                t1:32 = mem32[ctx + rast.RenderCtx.stops_cap]
                if t0 >=u t1 then
                    a0 := ctx
                    a1 = rast.ERR_OUT_OF_MEMORY
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                a0 := t0
                a0 <<= 4                        // GradStop.SIZE == 16
                t1 = mem64[ctx + rast.RenderCtx.stops_ptr]
                a0 += t1
                t1 = mem64[stack + frame.cur_off]
                mem64[a0 + rast.GradStop.offset_q16] = t1
                t1 = mem64[stack + frame.cur_col]
                mem32[a0 + rast.GradStop.argb] = t1:32
                t0 += 1
                mem32[ctx + rast.RenderCtx.stops_count] = t0:32
            end
            goto .gloop

        .gfinish:
            // Must have >= 2 stops, first == 0, last == 1 (Spec 13 §7)
            t0 = mem64[stack + frame.st_cnt]
            if t0 <u 2 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 = mem64[stack + frame.first_off]
            if t0 ~= 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 = mem64[stack + frame.prev_off]
            movi @t1, math.FIXED_ONE
            if t0 ~= t1 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            if is_val == 0 then
                t0 := def_idx
                t0 <<= 6
                def_p = mem64[ctx + rast.RenderCtx.defs_ptr]
                def_p += t0
                t0 = mem64[stack + frame.subk]
                mem8[def_p + rast.DefEntry.subkind] = t0
                t0 = mem64[stack + frame.st_start]
                mem64[def_p + rast.DefEntry.data_off] = t0
                t0 = mem64[stack + frame.st_cnt]
                mem64[def_p + rast.DefEntry.data_len] = t0
                t0 = mem64[stack + frame.p0]
                mem64[def_p + rast.DefEntry.p0] = t0
                t0 = mem64[stack + frame.p1]
                mem64[def_p + rast.DefEntry.p1] = t0
                t0 = mem64[stack + frame.p2]
                mem64[def_p + rast.DefEntry.p2] = t0
                t0 = mem64[stack + frame.p3]
                mem64[def_p + rast.DefEntry.p3] = t0
            end
            r0 = 1
        .done:
        end
        ret
    end

// parse_raster_block(ctx: *RenderCtx, ls: *LineScanner) -> ok: u64
// Parses `raster NAME png` ... base64 lines ... `end`.
// Decodes RFC 4648 base64 via std/enc/codec.asm and PNG via std/gfx/png.asm!
parse_raster_block:
    do
        let ctx_in @ abi.arg0, ls_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bls: u8[32], tok: u8[16], tok2: u8[16], pinfo: u8[16], pscr: u8[16], nm_p: u64, nm_l: u64, mark: u64, b64_buf: u64, b64_len: u64, png_buf: u64, png_len: u64, rgba_buf: u64, rgba_cap: u64, def_idx: u64), align 16
            let ctx @ abi.s0, ls @ abi.s1, is_val @ abi.s2, w_v @ abi.s3, h_v @ abi.s4, tmp_p @ abi.s5
            ctx := ctx_in
            ls := ls_in
            is_val:32 = mem32[ctx + rast.RenderCtx.validate_only]

            // Parse NAME
            a0 := ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            t0 = mem64[stack + frame.tok + TokenSpan.ptr]
            mem64[stack + frame.nm_p] = t0
            t0:32 = mem32[stack + frame.tok + TokenSpan.len]
            mem64[stack + frame.nm_l] = t0

            // Parse `png`
            a0 := ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_png
            a3 = 3
            invoke tok_eq
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_UNSUPPORTED
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            a0 := ctx
            a1 := ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            // Register DEF_RASTER
            a0 := ctx
            a1 = mem64[stack + frame.nm_p]
            a2 = mem64[stack + frame.nm_l]
            a3 = rast.DEF_RASTER
            invoke def_add
            if r0 <s 0 then
                r0 = 0
                goto .done
            end
            mem64[stack + frame.def_idx] = r0

            // In validate_only mode (no scratch arena), check lines until `end` are valid base64 chars
            if is_val ~= 0 then
                t0 = 0
                mem64[stack + frame.b64_len] = t0
            .val_rloop:
                a0 := ctx
                addr_stack @a1, frame.bls
                invoke lex_next_line
                if r0 == 0 then
                    a0 := ctx
                    a1 = rast.ERR_UNBALANCED
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                addr_stack @a0, frame.bls
                addr_stack @a1, frame.tok
                invoke lex_next_tok
                a0 = mem64[stack + frame.tok + TokenSpan.ptr]
                a1:32 = mem32[stack + frame.tok + TokenSpan.len]
                addr @a2, kw_end
                a3 = 3
                invoke tok_eq
                if r0 ~= 0 then
                    a0 := ctx
                    addr_stack @a1, frame.bls
                    invoke lex_expect_eol
                    if r0 == 0 then
                        goto .done
                    end
                    t0 = mem64[stack + frame.b64_len]
                    if t0 == 0 then
                        a0 := ctx
                        a1 = rast.ERR_SYNTAX
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    t0 &= 3
                    if t0 ~= 0 then
                        a0 := ctx
                        a1 = rast.ERR_SYNTAX
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    r0 = 1
                    goto .done
                end
                // Accumulate base64 chunk lengths (checking no extra tokens on line)
                t0:32 = mem32[stack + frame.tok + TokenSpan.len]
                t1 = mem64[stack + frame.b64_len]
                t1 += t0
                mem64[stack + frame.b64_len] = t1
                a0 := ctx
                addr_stack @a1, frame.bls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .val_rloop
            end

            // Render mode: collect all base64 lines into arena at arena_pos
            t0 = mem64[ctx + rast.RenderCtx.arena_pos]
            mem64[stack + frame.mark] = t0
            // Reserve temporary space from current arena_pos up to arena_end
            mem64[stack + frame.b64_buf] = t0
            t0 = 0
            mem64[stack + frame.b64_len] = t0

        .rloop:
            a0 := ctx
            addr_stack @a1, frame.bls
            invoke lex_next_line
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_UNBALANCED
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            addr_stack @a0, frame.bls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            a0 = mem64[stack + frame.tok + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok + TokenSpan.len]
            addr @a2, kw_end
            a3 = 3
            invoke tok_eq
            if r0 ~= 0 then
                a0 := ctx
                addr_stack @a1, frame.bls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                goto .decode_png
            end

            // Append base64 token bytes into b64_buf
            a2:32 = mem32[stack + frame.tok + TokenSpan.len]
            t0 = mem64[stack + frame.b64_buf]
            t1 = mem64[stack + frame.b64_len]
            t0 += t1
            a0 := t0
            a0 += a2
            a1 = mem64[ctx + rast.RenderCtx.arena_end]
            if a0 >u a1 then
                a0 := ctx
                a1 = rast.ERR_OUT_OF_MEMORY
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 := t0
            a1 = mem64[stack + frame.tok + TokenSpan.ptr]
            invoke rast.mem_copy
            t0:32 = mem32[stack + frame.tok + TokenSpan.len]
            t1 = mem64[stack + frame.b64_len]
            t1 += t0
            mem64[stack + frame.b64_len] = t1

            a0 := ctx
            addr_stack @a1, frame.bls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            goto .rloop

        .decode_png:
            t0 = mem64[stack + frame.b64_len]
            if t0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Advance arena_pos past b64_buf (8-byte aligned)
            a0 := ctx
            a1 := t0
            invoke rast.arena_alloc
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_OUT_OF_MEMORY
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Allocate raw PNG buffer (3/4 of b64_len + 4)
            a1 = mem64[stack + frame.b64_len]
            a1 >>= 2
            t0 = 3
            a1 *= t0
            a1 += 4
            a0 := ctx
            invoke rast.arena_alloc
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_OUT_OF_MEMORY
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[stack + frame.png_buf] = r0

            // Base64 decode via std/enc/codec.asm
            a3 = mem64[stack + frame.b64_len]
            a3 >>= 2
            t0 = 3
            a3 *= t0
            a3 += 4
            a0 = mem64[stack + frame.b64_buf]
            a1 = mem64[stack + frame.b64_len]
            a2 = mem64[stack + frame.png_buf]
            invoke codec.base64_decode
            if r1 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[stack + frame.png_len] = r0

            // Peek PNG IHDR width/height (bytes 16..23 BE32) BEFORE allocating RGBA buffer!
            if r0 <u 33 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            tmp_p = mem64[stack + frame.png_buf]
            // Read BE32 width at +16
            w_v = mem8[tmp_p + 16]
            w_v <<= 8
            t0 = mem8[tmp_p + 17]
            w_v |= t0
            w_v <<= 8
            t0 = mem8[tmp_p + 18]
            w_v |= t0
            w_v <<= 8
            t0 = mem8[tmp_p + 19]
            w_v |= t0

            h_v = mem8[tmp_p + 20]
            h_v <<= 8
            t0 = mem8[tmp_p + 21]
            h_v |= t0
            h_v <<= 8
            t0 = mem8[tmp_p + 22]
            h_v |= t0
            h_v <<= 8
            t0 = mem8[tmp_p + 23]
            h_v |= t0

            if w_v == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            if h_v == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            movi @t0, png.PNG_MAX_DIM
            if w_v >u t0 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            if h_v >u t0 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Check cumulative decoded raster pixels <= MAX_RASTER_PIXELS
            t0 := w_v
            t0 *= h_v
            t1 = mem64[ctx + rast.RenderCtx.raster_pixels]
            t1 += t0
            movi @a0, rast.MAX_RASTER_PIXELS
            if t1 >u a0 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.raster_pixels] = t1

            // Allocate permanent decoded RGBA buffer (w * h * 4) + temporary PNG scratch
            a1 := t0
            a1 <<= 2
            mem64[stack + frame.rgba_cap] = a1
            a0 := ctx
            invoke rast.arena_alloc
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_OUT_OF_MEMORY
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[stack + frame.rgba_buf] = r0

            // Use remaining arena space [arena_pos .. arena_end) as transient PngScratch
            t0 = mem64[ctx + rast.RenderCtx.arena_pos]
            t1 = mem64[ctx + rast.RenderCtx.arena_end]
            t1 -= t0
            mem64[stack + frame.pscr + png.PngScratch.buf] = t0
            mem64[stack + frame.pscr + png.PngScratch.cap] = t1

            a0 = mem64[stack + frame.png_buf]
            a1 = mem64[stack + frame.png_len]
            a2 = mem64[stack + frame.rgba_buf]
            a3 = mem64[stack + frame.rgba_cap]
            addr_stack @a4, frame.pinfo
            addr_stack @a5, frame.pscr
            invoke png.png_decode
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            // Record decoded raster pointer & (h<<32)|w in DefEntry
            t0 = mem64[stack + frame.def_idx]
            t0 <<= 6
            t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
            t0 += t1
            a0 = mem64[stack + frame.rgba_buf]
            mem64[t0 + rast.DefEntry.data_off] = a0
            a1:32 = mem32[stack + frame.pinfo + png.PngInfo.height]
            a1 <<= 32
            a2:32 = mem32[stack + frame.pinfo + png.PngInfo.width]
            a1 |= a2
            mem64[t0 + rast.DefEntry.data_len] = a1
            r0 = 1
        .done:
        end
        ret
    end

// _composite_temp_surface(ctx: *RenderCtx, src_pix: *const u32, ox: i32, oy: i32, wh_packed_and_alpha: u64)
// Wait: pack (src_w: u16 | src_h: u16 << 16 | alpha_u8: u8 << 32) into arg4 so only 5 args!
// Composites src_pix[src_w * src_h] at (ox, oy) onto ctx.cur_pixels using ctx.cur_clip & active blend_mode.
_composite_temp_surface:
    do
        let ctx_in @ abi.arg0, src_in @ abi.arg1, ox_in @ abi.arg2, oy_in @ abi.arg3, meta_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(src: u64, ox: i64, oy: i64, sw: u64, sh: u64, alpha: u64, b_mode: u64, py: u64, px: u64), align 16
            let ctx @ abi.s0, dy @ abi.s1, dx_r @ abi.s2, cov @ abi.s3, dst_w @ abi.s4, dst_h @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.src] = src_in
            ox_in <<= 32
            ox_in >>>= 32
            mem64[stack + frame.ox] = ox_in
            oy_in <<= 32
            oy_in >>>= 32
            mem64[stack + frame.oy] = oy_in

            t0 := meta_in
            t0 &= 0xFFFF
            mem64[stack + frame.sw] = t0
            t0 := meta_in
            t0 >>= 16
            t0 &= 0xFFFF
            mem64[stack + frame.sh] = t0
            t0 := meta_in
            t0 >>= 32
            t0 &= 0xFF
            mem64[stack + frame.alpha] = t0
            if t0 == 0 then
                goto .done
            end

            // Active state blend_mode
            t0:32 = mem32[ctx + rast.RenderCtx.state_top]
            movi @t1, rast.DrawState.SIZE
            t0 *= t1
            t1 = mem64[ctx + rast.RenderCtx.states_ptr]
            t1 += t0
            t0:32 = mem32[t1 + rast.DrawState.blend_mode]
            mem64[stack + frame.b_mode] = t0

            dst_w:32 = mem32[ctx + rast.RenderCtx.cur_w]
            dst_h:32 = mem32[ctx + rast.RenderCtx.cur_h]

            t0 = 0
            mem64[stack + frame.py] = t0
            t1 = mem64[stack + frame.sh]
            while t0 <u t1 do
                dy = mem64[stack + frame.oy]
                dy += t0
                if dy <s 0 then
                    goto .c_ny
                end
                if dy >=s dst_h then
                    goto .c_ny
                end

                a0 = 0
                mem64[stack + frame.px] = a0
                a1 = mem64[stack + frame.sw]
                while a0 <u a1 do
                    dx_r = mem64[stack + frame.ox]
                    dx_r += a0
                    if dx_r <s 0 then
                        goto .c_nx
                    end
                    if dx_r >=s dst_w then
                        goto .c_nx
                    end

                    t0 = mem64[stack + frame.sw]
                    t1 = mem64[stack + frame.py]
                    t0 *= t1
                    t0 += a0
                    t0 <<= 2
                    t1 = mem64[stack + frame.src]
                    a1:32 = mem32[t1 + t0]      // src pixel
                    t0 := a1
                    t0 >>= 24
                    if t0 == 0 then
                        goto .c_nx
                    end

                    cov = mem64[stack + frame.alpha]
                    t0 = mem64[ctx + rast.RenderCtx.cur_clip]
                    if t0 ~= 0 then
                        t1 := dst_w
                        t1 *= dy
                        t1 += dx_r
                        t0 = mem8[t0 + t1]
                        if t0 == 0 then
                            goto .c_nx
                        end
                        if t0 <u 255 then
                            cov *= t0
                            cov += 128
                            t1 := cov
                            t1 >>= 8
                            cov += t1
                            cov >>= 8
                            if cov == 0 then
                                goto .c_nx
                            end
                        end
                    end

                    t0 := dst_w
                    t0 *= dy
                    t0 += dx_r
                    t0 <<= 2
                    t1 = mem64[ctx + rast.RenderCtx.cur_pixels]
                    a0:32 = mem32[t1 + t0]
                    a2 := cov
                    a3 = mem64[stack + frame.b_mode]
                    invoke rast.blend_pixel_mode
                    a2 := r0

                    t0 := dst_w
                    t0 *= dy
                    t0 += dx_r
                    t0 <<= 2
                    t1 = mem64[ctx + rast.RenderCtx.cur_pixels]
                    mem32[t1 + t0] = a2:32

                .c_nx:
                    a0 = mem64[stack + frame.px]
                    a0 += 1
                    mem64[stack + frame.px] = a0
                    a1 = mem64[stack + frame.sw]
                end
            .c_ny:
                t0 = mem64[stack + frame.py]
                t0 += 1
                mem64[stack + frame.py] = t0
                t1 = mem64[stack + frame.sh]
            end
        .done:
        end
        ret
    end

// _get_ctm_ptr(ctx: *RenderCtx) -> ptr: *Matrix2D (or *DrawState when stage_pixels != 0)
_get_ctm_ptr:
    do
        let ctx @ abi.arg0
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t0:32 = mem32[ctx + rast.RenderCtx.state_top]
        t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
        if t1 == 0 then
            movi @t1, rast.Matrix2D.SIZE
        else
            movi @t1, rast.DrawState.SIZE
        end
        t0 *= t1
        t1 = mem64[ctx + rast.RenderCtx.states_ptr]
        t0 += t1
        r0 := t0
        ret
    end

// ============================================================================
// Iterative GVEC v1 Command Stream Parser & Executor (Zero Recursion!)
// ============================================================================

// parse_stream(ctx: *RenderCtx, blocks: *BlockFrame) -> ok: u64
parse_stream:
    do
        let ctx_in @ abi.arg0, blks_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        // Local frame: clip_locals[36] (144 B) + ls (32 B) + tokens (32 B) + mat (48 B) + rr/img args + temps ~= 640 B!
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(clip_loc: u8[144], ls: u8[32], tok: u8[16], tok2: u8[16], tmp_m: u8[48], rr_args: u8[48], img_args: u8[40], paint_kv: u64, blocks: u64, blk_top: u64, loc_push: u64, pos_pre: u64, st_p: u64, v0: i64, v1: i64, v2: i64, v3: i64, v4: i64, v5: i64, cnt_v: u64, is_sq: u64, x0_d: i64, y0_d: i64, x1_d: i64, y1_d: i64, m_buf: u64, c_buf: u64, l_w: u64, l_h: u64, tmp_a: u64), align 16
            let ctx @ abi.s0, op_p @ abi.s1, op_l @ abi.s2, is_val @ abi.s3, st_r @ abi.s4, tmp_r @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.blocks] = blks_in

            // Zero clip_loc[0..35]
            addr_stack @a0, frame.clip_loc
            t0 = 0
            t1 = 0
            while t1 <u 144 do
                mem64[a0 + t1] = t0
                t1 += 8
            end

            // Initialize BLK_TOP at blocks[0]
            mem32[blks_in + BlockFrame.kind] = t0:32
            mem32[blks_in + BlockFrame.saved_state] = t0:32
            mem32[blks_in + BlockFrame.saved_push] = t0:32
            mem64[stack + frame.blk_top] = t0
            mem64[stack + frame.loc_push] = t0

        .cmd_loop:
            // Record byte offset before fetching next logical line (for BLK_DEFINE body_end!)
            t0 = mem64[ctx + rast.RenderCtx.pos]
            mem64[stack + frame.pos_pre] = t0

            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_next_line
            if r0 == 0 then
                // Hit EOF (or end of BLK_DRAW replay slice)
                t0 = mem64[stack + frame.blk_top]
                t1 := t0
                movi @a0, BlockFrame.SIZE
                t1 *= a0
                a0 = mem64[stack + frame.blocks]
                t1 += a0
                a1:32 = mem32[t1 + BlockFrame.kind]

                if a1 == BLK_TOP then
                    // Check balanced push/pop and clip/unclip at document EOF
                    t0 = mem64[stack + frame.loc_push]
                    if t0 ~= 0 then
                        a0 := ctx
                        a1 = rast.ERR_UNBALANCED
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    t0:32 = mem32[ctx + rast.RenderCtx.state_top]
                    addr_stack @a0, frame.clip_loc
                    t0:32 = mem32[a0 + t0 * 4]
                    if t0 ~= 0 then
                        a0 := ctx
                        a1 = rast.ERR_UNBALANCED
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    r0 = 1
                    goto .done
                elseif a1 == BLK_DRAW then
                    // Finished replaying `draw @NAME` slice! Verify balance and restore caller state.
                    t0 = mem64[stack + frame.loc_push]
                    if t0 ~= 0 then
                        a0 := ctx
                        a1 = rast.ERR_UNBALANCED
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end
                    t0:32 = mem32[ctx + rast.RenderCtx.state_top]
                    addr_stack @a0, frame.clip_loc
                    t0:32 = mem32[a0 + t0 * 4]
                    if t0 ~= 0 then
                        a0 := ctx
                        a1 = rast.ERR_UNBALANCED
                        invoke rast.set_error
                        r0 = 0
                        goto .done
                    end

                    // Restore caller src_len, pos, line, state_top, loc_push, nesting_depth
                    a0 = mem64[t1 + BlockFrame.extra0]
                    mem64[ctx + rast.RenderCtx.src_len] = a0
                    a0 = mem64[t1 + BlockFrame.extra1]
                    mem64[ctx + rast.RenderCtx.pos] = a0
                    a0 = mem64[t1 + BlockFrame.extra2]
                    mem32[ctx + rast.RenderCtx.line] = a0:32
                    a0:32 = mem32[t1 + BlockFrame.saved_state]
                    mem32[ctx + rast.RenderCtx.state_top] = a0:32
                    a0:32 = mem32[t1 + BlockFrame.saved_push]
                    mem64[stack + frame.loc_push] = a0

                    t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
                    t0 -= 1
                    mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32
                    t0 = mem64[stack + frame.blk_top]
                    t0 -= 1
                    mem64[stack + frame.blk_top] = t0
                    goto .cmd_loop
                else
                    // Unterminated layer / define / mask block!
                    a0 := ctx
                    a1 = rast.ERR_UNBALANCED
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
            end

            // Increment expanded command count & enforce MAX_COMMANDS (Spec 13 §11)
            t0 = mem64[ctx + rast.RenderCtx.cmd_count]
            t0 += 1
            movi @t1, rast.MAX_COMMANDS
            if t0 >u t1 then
                a0 := ctx
                a1 = rast.ERR_LIMIT
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.cmd_count] = t0

            // Read command keyword token
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            op_p = mem64[stack + frame.tok + TokenSpan.ptr]
            op_l:32 = mem32[stack + frame.tok + TokenSpan.len]
            is_val:32 = mem32[ctx + rast.RenderCtx.validate_only]

            a0 := ctx
            invoke _get_ctm_ptr
            st_r := r0
            mem64[stack + frame.st_p] = st_r

            // ---- Block Terminators: `end`, `content` ----
            a0 := op_p
            a1 := op_l
            addr @a2, kw_end
            a3 = 3
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_end
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_content
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_content
            end

            // ---- Core Drawing State Commands ----
            a0 := op_p
            a1 := op_l
            addr @a2, kw_fill
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_fill
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_stroke
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_stroke
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_width
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_width
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_cap
            a3 = 3
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_cap
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_join
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_join
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_miter
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_miter
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_dash
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_dash
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_winding
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_winding
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_opacity
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_opacity
            end

            // ---- Transforms & State Stack ----
            a0 := op_p
            a1 := op_l
            addr @a2, kw_push
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_push
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_pop
            a3 = 3
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_pop
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_translate
            a3 = 9
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_translate
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_rotate
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_rotate
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_scale
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_scale
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_matrix
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_matrix
            end

            // ---- Geometry Commands ----
            a0 := op_p
            a1 := op_l
            addr @a2, kw_path
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_path
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_rect
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_rect
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_roundrect
            a3 = 9
            invoke tok_eq
            if r0 ~= 0 then
                t0 = 0
                mem64[stack + frame.is_sq] = t0
                goto .cmd_roundrect
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_squircle
            a3 = 8
            invoke tok_eq
            if r0 ~= 0 then
                t0 = 1
                mem64[stack + frame.is_sq] = t0
                goto .cmd_roundrect
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_circle
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_circle
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_ellipse
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_ellipse
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_polygon
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_polygon
            end

            // ---- Top-Level Definitions ----
            a0 := op_p
            a1 := op_l
            addr @a2, kw_linear
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.GRAD_LINEAR
                goto .cmd_grad
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_radial
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.GRAD_RADIAL
                goto .cmd_grad
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_conic
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.GRAD_CONIC
                goto .cmd_grad
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_define
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_define
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_raster
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_raster
            end

            // ---- Clipping, Layers, Reuse, Effects, Mask, Image ----
            a0 := op_p
            a1 := op_l
            addr @a2, kw_clip
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_clip
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_unclip
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_unclip
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_layer
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_layer
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_draw
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_draw
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_shadow
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_shadow
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_blur
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_blur
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_blend
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_blend
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_mask
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_mask
            end

            a0 := op_p
            a1 := op_l
            addr @a2, kw_image
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                goto .cmd_image
            end

            // Unknown command -> ERR_SYNTAX
            a0 := ctx
            a1 = rast.ERR_SYNTAX
            invoke rast.set_error
            r0 = 0
            goto .done

        // ====================================================================
        // Command Implementations
        // ====================================================================

        .cmd_fill:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr_stack @a3, frame.paint_kv
            invoke parse_paint
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                t0:32 = mem32[stack + frame.paint_kv + 0]
                mem32[st_r + rast.DrawState.fill_kind] = t0:32
                t0:32 = mem32[stack + frame.paint_kv + 4]
                mem32[st_r + rast.DrawState.fill_val] = t0:32
            end
            goto .cmd_loop

        .cmd_stroke:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr_stack @a3, frame.paint_kv
            invoke parse_paint
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                t0:32 = mem32[stack + frame.paint_kv + 0]
                mem32[st_r + rast.DrawState.stroke_kind] = t0:32
                t0:32 = mem32[stack + frame.paint_kv + 4]
                mem32[st_r + rast.DrawState.stroke_val] = t0:32
            end
            goto .cmd_loop

        .cmd_width:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v0]
            if t0 <=s 0 then
                goto .err_rng
            end
            if is_val == 0 then
                mem64[st_r + rast.DrawState.width_q16] = t0
            end
            goto .cmd_loop

        .cmd_cap:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_butt
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.CAP_BUTT
                goto .cap_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_round
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.CAP_ROUND
                goto .cap_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_square
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.CAP_SQUARE
                goto .cap_set
            end
            goto .err_syn
        .cap_set:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                mem32[st_r + rast.DrawState.cap] = tmp_r:32
            end
            goto .cmd_loop

        .cmd_join:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_miter
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.JOIN_MITER
                goto .join_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_round
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.JOIN_ROUND
                goto .join_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_bevel
            a3 = 5
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.JOIN_BEVEL
                goto .join_set
            end
            goto .err_syn
        .join_set:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                mem32[st_r + rast.DrawState.join] = tmp_r:32
            end
            goto .cmd_loop

        .cmd_miter:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v0]
            movi @t1, math.FIXED_ONE
            if t0 <s t1 then
                goto .err_rng
            end
            if is_val == 0 then
                mem64[st_r + rast.DrawState.miter_q16] = t0
            end
            goto .cmd_loop

        .cmd_dash:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_none
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                if is_val == 0 then
                    t0 = 0
                    mem32[st_r + rast.DrawState.dash_count] = t0:32
                    mem64[st_r + rast.DrawState.dash_offset] = t0
                end
                goto .cmd_loop
            end
            // Parse OFFSET then 2..32 (even) positive lengths
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_number
            if r1 == 0 then
                r0 = 0
                goto .done
            end
            if is_val == 0 then
                mem64[st_r + rast.DrawState.dash_offset] = r0
            end
            tmp_r = 0                           // dash count
        .dash_lp:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .dash_end
            end
            if tmp_r >=u rast.MAX_DASHES then
                goto .err_lim
            end
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_number
            if r1 == 0 then
                r0 = 0
                goto .done
            end
            if r0 <=s 0 then
                goto .err_rng
            end
            if is_val == 0 then
                t0 := st_r
                t0 += rast.DrawState.dash_arr
                mem64[t0 + tmp_r * 8] = r0
            end
            tmp_r += 1
            goto .dash_lp
        .dash_end:
            if tmp_r <u 2 then
                goto .err_syn
            end
            t0 := tmp_r
            t0 &= 1
            if t0 ~= 0 then
                goto .err_syn                   // must be even count
            end
            if is_val == 0 then
                mem32[st_r + rast.DrawState.dash_count] = tmp_r:32
            end
            goto .cmd_loop

        .cmd_winding:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_nonzero
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.WIND_NONZERO
                goto .wind_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_evenodd
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.WIND_EVENODD
                goto .wind_set
            end
            goto .err_syn
        .wind_set:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                mem32[st_r + rast.DrawState.winding] = tmp_r:32
            end
            goto .cmd_loop

        .cmd_opacity:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v0]
            if t0 <s 0 then
                goto .err_rng
            end
            movi @t1, math.FIXED_ONE
            if t0 >s t1 then
                goto .err_rng
            end
            if is_val == 0 then
                mem64[st_r + rast.DrawState.opacity_q16] = t0
            end
            goto .cmd_loop

        .cmd_shadow:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_none
            a3 = 4
            invoke tok_eq
            if r0 ~= 0 then
                a0 := ctx
                addr_stack @a1, frame.ls
                invoke lex_expect_eol
                if r0 == 0 then
                    goto .done
                end
                if is_val == 0 then
                    t0 = 0
                    mem32[st_r + rast.DrawState.shadow_on] = t0:32
                end
                goto .cmd_loop
            end
            // shadow DX DY R COLOR
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_number
            if r1 == 0 then
                r0 = 0
                goto .done
            end
            mem64[stack + frame.v0] = r0
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v2]
            if t0 <s 0 then
                goto .err_rng
            end
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_color
            if r1 == 0 then
                goto .err_syn
            end
            tmp_r := r0
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                t0 = mem64[stack + frame.v0]
                mem64[st_r + rast.DrawState.shadow_dx] = t0
                t0 = mem64[stack + frame.v1]
                mem64[st_r + rast.DrawState.shadow_dy] = t0
                t0 = mem64[stack + frame.v2]
                mem64[st_r + rast.DrawState.shadow_r] = t0
                mem32[st_r + rast.DrawState.shadow_color] = tmp_r:32
                t0 = 1
                mem32[st_r + rast.DrawState.shadow_on] = t0:32
            end
            goto .cmd_loop

        .cmd_blur:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v0]
            if t0 <s 0 then
                goto .err_rng
            end
            if is_val == 0 then
                mem64[st_r + rast.DrawState.blur_r_q16] = t0
            end
            goto .cmd_loop

        .cmd_blend:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_src_over
            a3 = 11
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.BLEND_SOURCE_OVER
                goto .blend_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_multiply
            a3 = 8
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.BLEND_MULTIPLY
                goto .blend_set
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_screen
            a3 = 6
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.BLEND_SCREEN
                goto .blend_set
            end
            goto .err_syn
        .blend_set:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                mem32[st_r + rast.DrawState.blend_mode] = tmp_r:32
            end
            goto .cmd_loop

        // ---- push / pop ----
        .cmd_push:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            if t0 >=u rast.MAX_NESTING then
                goto .err_lim
            end
            t0 += 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32

            t0 = mem64[stack + frame.loc_push]
            t0 += 1
            mem64[stack + frame.loc_push] = t0

            // Copy active state to state_top + 1
            t0:32 = mem32[ctx + rast.RenderCtx.state_top]
            t0 += 1
            mem32[ctx + rast.RenderCtx.state_top] = t0:32
            addr_stack @a0, frame.clip_loc
            t1 = 0
            mem32[a0 + t0 * 4] = t1:32

            t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t1 == 0 then
                a2 = rast.Matrix2D.SIZE
            else
                movi @a2, rast.DrawState.SIZE
            end
            a0 := st_r
            a0 += a2
            a1 := st_r
            invoke rast.mem_copy
            goto .cmd_loop

        .cmd_pop:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.loc_push]
            if t0 == 0 then
                goto .err_unbal
            end
            // Cannot pop with unclosed clips at this push level!
            t1:32 = mem32[ctx + rast.RenderCtx.state_top]
            addr_stack @a0, frame.clip_loc
            a1:32 = mem32[a0 + t1 * 4]
            if a1 ~= 0 then
                goto .err_unbal
            end
            t0 -= 1
            mem64[stack + frame.loc_push] = t0
            t1 -= 1
            mem32[ctx + rast.RenderCtx.state_top] = t1:32
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            t0 -= 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32
            goto .cmd_loop

        // ---- Transforms: translate / rotate / scale / matrix ----
        .cmd_translate:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            addr_stack @a0, frame.tmp_m
            invoke rast.mat_identity
            t0 = mem64[stack + frame.v0]
            mem64[stack + frame.tmp_m + rast.Matrix2D.e] = t0
            t0 = mem64[stack + frame.v1]
            mem64[stack + frame.tmp_m + rast.Matrix2D.f] = t0
            goto .apply_mat

        .cmd_rotate:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            addr_stack @a0, frame.tmp_m
            invoke rast.mat_identity
            a0 = mem64[stack + frame.v0]
            invoke math.cosine_degrees_q16
            mem64[stack + frame.tmp_m + rast.Matrix2D.a] = r0
            mem64[stack + frame.tmp_m + rast.Matrix2D.d] = r0
            a0 = mem64[stack + frame.v0]
            invoke math.sine_degrees_q16
            mem64[stack + frame.tmp_m + rast.Matrix2D.b] = r0
            r0 = -r0
            mem64[stack + frame.tmp_m + rast.Matrix2D.c] = r0
            goto .apply_mat

        .cmd_scale:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            addr_stack @a0, frame.tmp_m
            invoke rast.mat_identity
            t0 = mem64[stack + frame.v0]
            mem64[stack + frame.tmp_m + rast.Matrix2D.a] = t0
            t0 = mem64[stack + frame.v1]
            mem64[stack + frame.tmp_m + rast.Matrix2D.d] = t0
            addr_stack @a0, frame.tmp_m
            invoke rast.mat_check_valid
            if r0 == 0 then
                goto .err_rng
            end
            goto .apply_mat

        .cmd_matrix:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v4
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v5
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v0]
            mem64[stack + frame.tmp_m + rast.Matrix2D.a] = t0
            t0 = mem64[stack + frame.v1]
            mem64[stack + frame.tmp_m + rast.Matrix2D.b] = t0
            t0 = mem64[stack + frame.v2]
            mem64[stack + frame.tmp_m + rast.Matrix2D.c] = t0
            t0 = mem64[stack + frame.v3]
            mem64[stack + frame.tmp_m + rast.Matrix2D.d] = t0
            t0 = mem64[stack + frame.v4]
            mem64[stack + frame.tmp_m + rast.Matrix2D.e] = t0
            t0 = mem64[stack + frame.v5]
            mem64[stack + frame.tmp_m + rast.Matrix2D.f] = t0
            addr_stack @a0, frame.tmp_m
            invoke rast.mat_check_valid
            if r0 == 0 then
                goto .err_rng
            end

        .apply_mat:
            a0 := st_r
            a1 := st_r
            addr_stack @a2, frame.tmp_m
            invoke rast.mat_mul
            if r0 == 0 then
                goto .err_rng
            end
            a0 := st_r
            invoke rast.mat_check_valid
            if r0 == 0 then
                goto .err_rng
            end
            goto .cmd_loop

        // ---- Geometry: rect / roundrect / squircle / circle / ellipse / polygon / path ----
        .cmd_rect:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v2]
            t1 = mem64[stack + frame.v3]
            if t0 <=s 0 then
                goto .err_rng
            end
            if t1 <=s 0 then
                goto .err_rng
            end

            // Check 4 corners against CTM
            a0 := st_r
            a1 = mem64[stack + frame.v0]
            a2 = mem64[stack + frame.v1]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end
            a0 := st_r
            a1 = mem64[stack + frame.v0]
            t0 = mem64[stack + frame.v2]
            a1 += t0
            a2 = mem64[stack + frame.v1]
            t0 = mem64[stack + frame.v3]
            a2 += t0
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end

            if is_val == 0 then
                a0 := ctx
                a1 = mem64[stack + frame.v0]
                a2 = mem64[stack + frame.v1]
                a3 = mem64[stack + frame.v2]
                a4 = mem64[stack + frame.v3]
                invoke rast.build_rect
                if r0 == 0 then
                    goto .err_oom
                end
                a0 := ctx
                invoke rast.paint_shape
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        .cmd_roundrect:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v4
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            // Validate W > 0, H > 0, 0 <= R <= min(W, H) / 2
            t0 = mem64[stack + frame.v2]
            t1 = mem64[stack + frame.v3]
            if t0 <=s 0 then
                goto .err_rng
            end
            if t1 <=s 0 then
                goto .err_rng
            end
            if t1 <s t0 then
                t0 := t1
            end
            t0 >>>= 1                           // min(W, H) / 2
            t1 = mem64[stack + frame.v4]
            if t1 <s 0 then
                goto .err_rng
            end
            if t1 >s t0 then
                goto .err_rng
            end

            a0 := st_r
            a1 = mem64[stack + frame.v0]
            a2 = mem64[stack + frame.v1]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end
            a0 := st_r
            a1 = mem64[stack + frame.v0]
            t0 = mem64[stack + frame.v2]
            a1 += t0
            a2 = mem64[stack + frame.v1]
            t0 = mem64[stack + frame.v3]
            a2 += t0
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end

            if is_val == 0 then
                t0 = mem64[stack + frame.v0]
                mem64[stack + frame.rr_args + rast.RoundRectArgs.x] = t0
                t0 = mem64[stack + frame.v1]
                mem64[stack + frame.rr_args + rast.RoundRectArgs.y] = t0
                t0 = mem64[stack + frame.v2]
                mem64[stack + frame.rr_args + rast.RoundRectArgs.w] = t0
                t0 = mem64[stack + frame.v3]
                mem64[stack + frame.rr_args + rast.RoundRectArgs.h] = t0
                t0 = mem64[stack + frame.v4]
                mem64[stack + frame.rr_args + rast.RoundRectArgs.r] = t0
                t0 = mem64[stack + frame.is_sq]
                mem64[stack + frame.rr_args + rast.RoundRectArgs.is_squircle] = t0
                a0 := ctx
                addr_stack @a1, frame.rr_args
                invoke rast.build_roundrect
                if r0 == 0 then
                    goto .err_oom
                end
                a0 := ctx
                invoke rast.paint_shape
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        .cmd_circle:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v2]
            if t0 <=s 0 then
                goto .err_rng
            end
            mem64[stack + frame.v3] = t0
            goto .do_ellipse_body

        .cmd_ellipse:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v2]
            t1 = mem64[stack + frame.v3]
            if t0 <=s 0 then
                goto .err_rng
            end
            if t1 <=s 0 then
                goto .err_rng
            end

        .do_ellipse_body:
            a0 := st_r
            a1 = mem64[stack + frame.v0]
            t0 = mem64[stack + frame.v2]
            a1 -= t0
            a2 = mem64[stack + frame.v1]
            t0 = mem64[stack + frame.v3]
            a2 -= t0
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end
            a0 := st_r
            a1 = mem64[stack + frame.v0]
            t0 = mem64[stack + frame.v2]
            a1 += t0
            a2 = mem64[stack + frame.v1]
            t0 = mem64[stack + frame.v3]
            a2 += t0
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end

            if is_val == 0 then
                a0 := ctx
                a1 = mem64[stack + frame.v0]
                a2 = mem64[stack + frame.v1]
                a3 = mem64[stack + frame.v2]
                a4 = mem64[stack + frame.v3]
                invoke rast.build_ellipse
                if r0 == 0 then
                    goto .err_oom
                end
                a0 := ctx
                invoke rast.paint_shape
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        .cmd_polygon:
            if is_val == 0 then
                a0 := ctx
                invoke rast.shape_begin
                if r0 == 0 then
                    goto .err_rng
                end
            end
            tmp_r = 0                           // vertex count
        .poly_lp:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .poly_done
            end
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_number
            if r1 == 0 then
                r0 = 0
                goto .done
            end
            mem64[stack + frame.v0] = r0

            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end

            a0 := st_r
            a1 = mem64[stack + frame.v0]
            a2 = mem64[stack + frame.v1]
            a3 = 0
            invoke rast.mat_apply_checked
            if r0 == 0 then
                goto .err_rng
            end

            if is_val == 0 then
                a0 := ctx
                a1 = mem64[stack + frame.v0]
                a2 = mem64[stack + frame.v1]
                if tmp_r == 0 then
                    invoke rast.contour_begin
                else
                    invoke rast.contour_add_pt
                end
                if r0 == 0 then
                    goto .err_oom
                end
            end
            tmp_r += 1
            goto .poly_lp
        .poly_done:
            if tmp_r <u 3 then
                goto .err_syn                   // polygon requires >= 3 vertices
            end
            if is_val == 0 then
                a0 := ctx
                invoke rast.contour_close_cur
                a0 := ctx
                invoke rast.paint_shape
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        .cmd_path:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            a1 = 0
            invoke parse_path_block
            if r0 == 0 then
                goto .done
            end
            if is_val == 0 then
                a0 := ctx
                invoke rast.paint_shape
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        // ---- Top-Level Definitions: linear/radial/conic, raster, define ----
        .cmd_grad:
            t0 = mem64[stack + frame.blk_top]
            if t0 ~= 0 then
                goto .err_syn
            end
            t0 = mem64[stack + frame.loc_push]
            if t0 ~= 0 then
                goto .err_syn
            end
            a0 := ctx
            a1 := tmp_r
            addr_stack @a2, frame.ls
            invoke parse_gradient_block
            if r0 == 0 then
                goto .done
            end
            goto .cmd_loop

        .cmd_raster:
            t0 = mem64[stack + frame.blk_top]
            if t0 ~= 0 then
                goto .err_syn
            end
            t0 = mem64[stack + frame.loc_push]
            if t0 ~= 0 then
                goto .err_syn
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke parse_raster_block
            if r0 == 0 then
                goto .done
            end
            goto .cmd_loop

        .cmd_define:
            t0 = mem64[stack + frame.blk_top]
            if t0 ~= 0 then
                goto .err_syn
            end
            t0 = mem64[stack + frame.loc_push]
            if t0 ~= 0 then
                goto .err_syn
            end
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            // Validate ident & uniqueness NOW, but do NOT insert into defs[] until `end` (prevents recursion!)
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke parse_ident
            if r0 == 0 then
                goto .err_syn
            end
            a0 := ctx
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            invoke def_find
            if r0 >=s 0 then
                goto .err_ref
            end

            // Check combined nesting limit
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            if t0 >=u rast.MAX_NESTING then
                goto .err_lim
            end
            t0 += 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32

            // Push BLK_DEFINE frame
            t0 = mem64[stack + frame.blk_top]
            t0 += 1
            mem64[stack + frame.blk_top] = t0
            movi @t1, BlockFrame.SIZE
            t0 *= t1
            t1 = mem64[stack + frame.blocks]
            t0 += t1

            a0 = BLK_DEFINE
            mem32[t0 + BlockFrame.kind] = a0:32
            a0:32 = mem32[ctx + rast.RenderCtx.state_top]
            mem32[t0 + BlockFrame.saved_state] = a0:32
            a1 = mem64[stack + frame.loc_push]
            mem32[t0 + BlockFrame.saved_push] = a1:32
            mem32[t0 + BlockFrame.saved_val] = is_val:32

            // Pack (name_len << 32) | name_off into extra0; body_start = ctx.pos into extra1
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2 = mem64[ctx + rast.RenderCtx.src_ptr]
            a1 -= a2                            // name_off
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            a2 <<= 32
            a1 |= a2
            mem64[t0 + BlockFrame.extra0] = a1
            a1 = mem64[ctx + rast.RenderCtx.pos]
            mem64[t0 + BlockFrame.extra1] = a1

            // Switch to validate_only=1 while validating define body; push fresh identity state
            a1 = 1
            mem32[ctx + rast.RenderCtx.validate_only] = a1:32
            a1 = 0
            mem64[stack + frame.loc_push] = a1

            a0 += 1
            mem32[ctx + rast.RenderCtx.state_top] = a0:32
            addr_stack @a2, frame.clip_loc
            mem32[a2 + a0 * 4] = a1:32
            a0 := ctx
            invoke _get_ctm_ptr
            a0 := r0
            invoke rast.mat_identity
            goto .cmd_loop

        // ---- clip / unclip ----
        .cmd_clip:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_nonzero
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.WIND_NONZERO
                goto .clip_body
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_evenodd
            a3 = 7
            invoke tok_eq
            if r0 ~= 0 then
                tmp_r = rast.WIND_EVENODD
                goto .clip_body
            end
            goto .err_syn
        .clip_body:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            if t0 >=u rast.MAX_NESTING then
                goto .err_lim
            end
            a0 := ctx
            a1 = 1
            invoke parse_path_block
            if r0 == 0 then
                goto .done
            end
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            t0 += 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32
            t0:32 = mem32[ctx + rast.RenderCtx.state_top]
            addr_stack @a0, frame.clip_loc
            t1:32 = mem32[a0 + t0 * 4]
            t1 += 1
            mem32[a0 + t0 * 4] = t1:32

            if is_val == 0 then
                a0 := ctx
                a1 := tmp_r
                invoke rast.apply_clip_path
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        .cmd_unclip:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0:32 = mem32[ctx + rast.RenderCtx.state_top]
            addr_stack @a0, frame.clip_loc
            t1:32 = mem32[a0 + t0 * 4]
            if t1 == 0 then
                goto .err_unbal                 // unclip cannot cross push or lexical block boundary!
            end
            t1 -= 1
            mem32[a0 + t0 * 4] = t1:32
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            t0 -= 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32

            if is_val == 0 then
                t0:32 = mem32[ctx + rast.RenderCtx.clip_top]
                t0 -= 1
                mem32[ctx + rast.RenderCtx.clip_top] = t0:32
                t0 <<= 4
                t1 = mem64[ctx + rast.RenderCtx.clips_ptr]
                t0 += t1
                a0 = mem64[t0 + rast.ClipEntry.prev_mask]
                mem64[ctx + rast.RenderCtx.cur_clip] = a0
                a0 = mem64[t0 + rast.ClipEntry.arena_mark]
                mem64[ctx + rast.RenderCtx.arena_pos] = a0
            end
            goto .cmd_loop

        // ---- layer X Y W H ALPHA ... end ----
        .cmd_layer:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v4
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            // Validate W > 0, H > 0, 0 <= ALPHA <= 1
            t0 = mem64[stack + frame.v2]
            t1 = mem64[stack + frame.v3]
            if t0 <=s 0 then
                goto .err_rng
            end
            if t1 <=s 0 then
                goto .err_rng
            end
            t0 = mem64[stack + frame.v4]
            if t0 <s 0 then
                goto .err_rng
            end
            movi @t1, math.FIXED_ONE
            if t0 >s t1 then
                goto .err_rng
            end

            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            if t0 >=u rast.MAX_NESTING then
                goto .err_lim
            end
            t0 += 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32

            // Compute alpha_u8
            t0 = mem64[stack + frame.v4]
            t1 := t0
            t1 <<= 8
            t1 -= t0
            movi @a0, 32768
            t1 += a0
            t1 >>= 16
            if t1 >u 255 then
                t1 = 255
            end
            mem64[stack + frame.tmp_a] = t1

            // Save parent surface & state into BlockFrame[blk_top + 1]
            t0 = mem64[stack + frame.blk_top]
            t0 += 1
            mem64[stack + frame.blk_top] = t0
            movi @t1, BlockFrame.SIZE
            t0 *= t1
            t1 = mem64[stack + frame.blocks]
            tmp_r := t0
            tmp_r += t1

            a0 = BLK_LAYER
            mem32[tmp_r + BlockFrame.kind] = a0:32
            a0:32 = mem32[ctx + rast.RenderCtx.state_top]
            mem32[tmp_r + BlockFrame.saved_state] = a0:32
            a1 = mem64[stack + frame.loc_push]
            mem32[tmp_r + BlockFrame.saved_push] = a1:32
            a1 = mem64[ctx + rast.RenderCtx.cur_pixels]
            mem64[tmp_r + BlockFrame.saved_pixels] = a1
            a1 = mem64[ctx + rast.RenderCtx.cur_clip]
            mem64[tmp_r + BlockFrame.saved_clip] = a1
            a1:32 = mem32[ctx + rast.RenderCtx.cur_h]
            a1 <<= 32
            a2:32 = mem32[ctx + rast.RenderCtx.cur_w]
            a1 |= a2
            mem64[tmp_r + BlockFrame.saved_wh] = a1
            a1:32 = mem32[ctx + rast.RenderCtx.cur_oy]
            a1 <<= 32
            a2:32 = mem32[ctx + rast.RenderCtx.cur_ox]
            a1 |= a2
            mem64[tmp_r + BlockFrame.saved_oxy] = a1
            a1 = mem64[ctx + rast.RenderCtx.arena_pos]
            mem64[tmp_r + BlockFrame.arena_mark] = a1

            // Push copy of state for isolated layer
            a0 += 1
            mem32[ctx + rast.RenderCtx.state_top] = a0:32
            addr_stack @a2, frame.clip_loc
            t1 = 0
            mem32[a2 + a0 * 4] = t1:32
            mem64[stack + frame.loc_push] = t1

            t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t1 == 0 then
                a2 = rast.Matrix2D.SIZE
            else
                movi @a2, rast.DrawState.SIZE
            end
            a0 := st_r
            a0 += a2
            a1 := st_r
            invoke rast.mem_copy

            if is_val == 0 then
                // Compute transformed device bbox of (X, Y, W, H) intersected with cur_w x cur_h
                a0 := ctx
                invoke rast.compute_dev_ctm
                if r0 == 0 then
                    goto .err_rng
                end
                movi @t0, 0x7FFFFFFF
                mem64[stack + frame.x0_d] = t0
                mem64[stack + frame.y0_d] = t0
                movi @t0, -0x7FFFFFFF
                mem64[stack + frame.x1_d] = t0
                mem64[stack + frame.y1_d] = t0

                t0 = 0
                mem64[stack + frame.cnt_v] = t0
                while t0 <u 4 do
                    a1 = mem64[stack + frame.v0]
                    t1 := t0
                    t1 &= 1
                    if t1 ~= 0 then
                        a2 = mem64[stack + frame.v2]
                        a1 += a2
                    end
                    a2 = mem64[stack + frame.v1]
                    t1 := t0
                    t1 &= 2
                    if t1 ~= 0 then
                        a3 = mem64[stack + frame.v3]
                        a2 += a3
                    end
                    a0 := ctx
                    a0 += rast.RenderCtx.dev_ctm
                    invoke rast.mat_apply
                    t0 := r0
                    t0 >>>= 16
                    t1 = mem64[stack + frame.x0_d]
                    if t0 <s t1 then
                        mem64[stack + frame.x0_d] = t0
                    end
                    t0 := r0
                    movi @t1, 65535
                    t0 += t1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.x1_d]
                    if t0 >s t1 then
                        mem64[stack + frame.x1_d] = t0
                    end
                    t0 := r1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.y0_d]
                    if t0 <s t1 then
                        mem64[stack + frame.y0_d] = t0
                    end
                    t0 := r1
                    movi @t1, 65535
                    t0 += t1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.y1_d]
                    if t0 >s t1 then
                        mem64[stack + frame.y1_d] = t0
                    end
                    t0 = mem64[stack + frame.cnt_v]
                    t0 += 1
                    mem64[stack + frame.cnt_v] = t0
                end

                // Clamp to [0..cur_w) x [0..cur_h)
                t0 = mem64[stack + frame.x0_d]
                if t0 <s 0 then
                    t0 = 0
                    mem64[stack + frame.x0_d] = t0
                end
                t0 = mem64[stack + frame.y0_d]
                if t0 <s 0 then
                    t0 = 0
                    mem64[stack + frame.y0_d] = t0
                end
                t0 = mem64[stack + frame.x1_d]
                t1:32 = mem32[ctx + rast.RenderCtx.cur_w]
                if t0 >s t1 then
                    mem64[stack + frame.x1_d] = t1
                end
                t0 = mem64[stack + frame.y1_d]
                t1:32 = mem32[ctx + rast.RenderCtx.cur_h]
                if t0 >s t1 then
                    mem64[stack + frame.y1_d] = t1
                end

                t0 = mem64[stack + frame.x1_d]
                t1 = mem64[stack + frame.x0_d]
                if t0 >s t1 then
                    t0 -= t1
                else
                    t0 = 0
                end
                mem64[stack + frame.l_w] = t0

                a0 = mem64[stack + frame.y1_d]
                a1 = mem64[stack + frame.y0_d]
                if a0 >s a1 then
                    a0 -= a1
                else
                    a0 = 0
                end
                mem64[stack + frame.l_h] = a0

                // Store layer meta in extra0/extra1
                t1 := a0
                t1 <<= 16
                a1 := t0
                a1 |= t1
                t1 = mem64[stack + frame.tmp_a]
                t1 <<= 32
                a1 |= t1
                mem64[tmp_r + BlockFrame.extra0] = a1   // lw | (lh<<16) | (alpha<<32)

                t1 = mem64[stack + frame.y0_d]
                t1 <<= 32
                a2 = mem64[stack + frame.x0_d]
                a2:32 := a2:32
                t1 |= a2
                mem64[tmp_r + BlockFrame.extra1] = t1   // (y0_d << 32) | x0_d

                if t0 ~= 0 then
                    if a0 ~= 0 then
                        a1 := t0
                        a1 *= a0
                        a1 <<= 2
                        a0 := ctx
                        invoke rast.arena_alloc_zero
                        if r0 == 0 then
                            goto .err_oom
                        end
                        mem64[ctx + rast.RenderCtx.cur_pixels] = r0
                        t0 = 0
                        mem64[ctx + rast.RenderCtx.cur_clip] = t0
                        t0 = mem64[stack + frame.l_w]
                        mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                        t0 = mem64[stack + frame.l_h]
                        mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                        t0:32 = mem32[ctx + rast.RenderCtx.cur_ox]
                        t0 <<= 32
                        t0 >>>= 32
                        t1 = mem64[stack + frame.x0_d]
                        t0 += t1
                        mem32[ctx + rast.RenderCtx.cur_ox] = t0:32
                        t0:32 = mem32[ctx + rast.RenderCtx.cur_oy]
                        t0 <<= 32
                        t0 >>>= 32
                        t1 = mem64[stack + frame.y0_d]
                        t0 += t1
                        mem32[ctx + rast.RenderCtx.cur_oy] = t0:32
                    else
                        t0 = 0
                        mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                        mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                    end
                else
                    t0 = 0
                    mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                    mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                end
            end
            goto .cmd_loop

        // ---- mask X Y W H ... content ... end ----
        .cmd_mask:
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v2]
            t1 = mem64[stack + frame.v3]
            if t0 <=s 0 then
                goto .err_rng
            end
            if t1 <=s 0 then
                goto .err_rng
            end

            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            if t0 >=u rast.MAX_NESTING then
                goto .err_lim
            end
            t0 += 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32

            t0 = mem64[stack + frame.blk_top]
            t0 += 1
            mem64[stack + frame.blk_top] = t0
            movi @t1, BlockFrame.SIZE
            t0 *= t1
            t1 = mem64[stack + frame.blocks]
            tmp_r := t0
            tmp_r += t1

            a0 = BLK_MASK_A
            mem32[tmp_r + BlockFrame.kind] = a0:32
            a0:32 = mem32[ctx + rast.RenderCtx.state_top]
            mem32[tmp_r + BlockFrame.saved_state] = a0:32
            a1 = mem64[stack + frame.loc_push]
            mem32[tmp_r + BlockFrame.saved_push] = a1:32
            a1 = mem64[ctx + rast.RenderCtx.cur_pixels]
            mem64[tmp_r + BlockFrame.saved_pixels] = a1
            a1 = mem64[ctx + rast.RenderCtx.cur_clip]
            mem64[tmp_r + BlockFrame.saved_clip] = a1
            a1:32 = mem32[ctx + rast.RenderCtx.cur_h]
            a1 <<= 32
            a2:32 = mem32[ctx + rast.RenderCtx.cur_w]
            a1 |= a2
            mem64[tmp_r + BlockFrame.saved_wh] = a1
            a1:32 = mem32[ctx + rast.RenderCtx.cur_oy]
            a1 <<= 32
            a2:32 = mem32[ctx + rast.RenderCtx.cur_ox]
            a1 |= a2
            mem64[tmp_r + BlockFrame.saved_oxy] = a1
            a1 = mem64[ctx + rast.RenderCtx.arena_pos]
            mem64[tmp_r + BlockFrame.arena_mark] = a1

            // Push state copy for mask alpha block
            a0 += 1
            mem32[ctx + rast.RenderCtx.state_top] = a0:32
            addr_stack @a2, frame.clip_loc
            t1 = 0
            mem32[a2 + a0 * 4] = t1:32
            mem64[stack + frame.loc_push] = t1

            t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t1 == 0 then
                a2 = rast.Matrix2D.SIZE
            else
                movi @a2, rast.DrawState.SIZE
            end
            a0 := st_r
            a0 += a2
            a1 := st_r
            invoke rast.mem_copy

            if is_val == 0 then
                // Use full active surface size clamped to transformed mask bbox
                a0 := ctx
                invoke rast.compute_dev_ctm
                if r0 == 0 then
                    goto .err_rng
                end
                movi @t0, 0x7FFFFFFF
                mem64[stack + frame.x0_d] = t0
                mem64[stack + frame.y0_d] = t0
                movi @t0, -0x7FFFFFFF
                mem64[stack + frame.x1_d] = t0
                mem64[stack + frame.y1_d] = t0

                t0 = 0
                mem64[stack + frame.cnt_v] = t0
                while t0 <u 4 do
                    a1 = mem64[stack + frame.v0]
                    t1 := t0
                    t1 &= 1
                    if t1 ~= 0 then
                        a2 = mem64[stack + frame.v2]
                        a1 += a2
                    end
                    a2 = mem64[stack + frame.v1]
                    t1 := t0
                    t1 &= 2
                    if t1 ~= 0 then
                        a3 = mem64[stack + frame.v3]
                        a2 += a3
                    end
                    a0 := ctx
                    a0 += rast.RenderCtx.dev_ctm
                    invoke rast.mat_apply
                    t0 := r0
                    t0 >>>= 16
                    t1 = mem64[stack + frame.x0_d]
                    if t0 <s t1 then
                        mem64[stack + frame.x0_d] = t0
                    end
                    t0 := r0
                    movi @t1, 65535
                    t0 += t1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.x1_d]
                    if t0 >s t1 then
                        mem64[stack + frame.x1_d] = t0
                    end
                    t0 := r1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.y0_d]
                    if t0 <s t1 then
                        mem64[stack + frame.y0_d] = t0
                    end
                    t0 := r1
                    movi @t1, 65535
                    t0 += t1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.y1_d]
                    if t0 >s t1 then
                        mem64[stack + frame.y1_d] = t0
                    end
                    t0 = mem64[stack + frame.cnt_v]
                    t0 += 1
                    mem64[stack + frame.cnt_v] = t0
                end

                t0 = mem64[stack + frame.x0_d]
                if t0 <s 0 then
                    t0 = 0
                    mem64[stack + frame.x0_d] = t0
                end
                t0 = mem64[stack + frame.y0_d]
                if t0 <s 0 then
                    t0 = 0
                    mem64[stack + frame.y0_d] = t0
                end
                t0 = mem64[stack + frame.x1_d]
                t1:32 = mem32[ctx + rast.RenderCtx.cur_w]
                if t0 >s t1 then
                    mem64[stack + frame.x1_d] = t1
                end
                t0 = mem64[stack + frame.y1_d]
                t1:32 = mem32[ctx + rast.RenderCtx.cur_h]
                if t0 >s t1 then
                    mem64[stack + frame.y1_d] = t1
                end

                t0 = mem64[stack + frame.x1_d]
                t1 = mem64[stack + frame.x0_d]
                if t0 >s t1 then
                    t0 -= t1
                else
                    t0 = 0
                end
                mem64[stack + frame.l_w] = t0

                a0 = mem64[stack + frame.y1_d]
                a1 = mem64[stack + frame.y0_d]
                if a0 >s a1 then
                    a0 -= a1
                else
                    a0 = 0
                end
                mem64[stack + frame.l_h] = a0

                // Pack (x0_d: u16) | (y0_d: u16 << 16) | (l_w: u16 << 32) | (l_h: u16 << 48) in extra1
                t1 := t0
                t1 <<= 32
                a2 := a0
                a2 <<= 48
                t1 |= a2
                a2 = mem64[stack + frame.y0_d]
                a2 &= 0xFFFF
                a2 <<= 16
                t1 |= a2
                a2 = mem64[stack + frame.x0_d]
                a2 &= 0xFFFF
                t1 |= a2
                mem64[tmp_r + BlockFrame.extra1] = t1

                if t0 ~= 0 then
                    if a0 ~= 0 then
                        a1 := t0
                        a1 *= a0
                        a1 <<= 2
                        a0 := ctx
                        invoke rast.arena_alloc_zero
                        if r0 == 0 then
                            goto .err_oom
                        end
                        mem64[tmp_r + BlockFrame.extra0] = r0   // mask_buf

                        a1 = mem64[stack + frame.l_w]
                        a2 = mem64[stack + frame.l_h]
                        a1 *= a2
                        a1 <<= 2
                        a0 := ctx
                        invoke rast.arena_alloc_zero
                        if r0 == 0 then
                            goto .err_oom
                        end
                        mem64[tmp_r + BlockFrame.extra2] = r0   // content_buf

                        // Switch active surface to mask_buf first!
                        t0 = mem64[tmp_r + BlockFrame.extra0]
                        mem64[ctx + rast.RenderCtx.cur_pixels] = t0
                        t0 = 0
                        mem64[ctx + rast.RenderCtx.cur_clip] = t0
                        t0 = mem64[stack + frame.l_w]
                        mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                        t0 = mem64[stack + frame.l_h]
                        mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                        t0:32 = mem32[ctx + rast.RenderCtx.cur_ox]
                        t0 <<= 32
                        t0 >>>= 32
                        t1 = mem64[stack + frame.x0_d]
                        t0 += t1
                        mem32[ctx + rast.RenderCtx.cur_ox] = t0:32
                        t0:32 = mem32[ctx + rast.RenderCtx.cur_oy]
                        t0 <<= 32
                        t0 >>>= 32
                        t1 = mem64[stack + frame.y0_d]
                        t0 += t1
                        mem32[ctx + rast.RenderCtx.cur_oy] = t0:32
                    else
                        t0 = 0
                        mem64[tmp_r + BlockFrame.extra0] = t0
                        mem64[tmp_r + BlockFrame.extra2] = t0
                        mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                        mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                    end
                else
                    t0 = 0
                    mem64[tmp_r + BlockFrame.extra0] = t0
                    mem64[tmp_r + BlockFrame.extra2] = t0
                    mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                    mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                end
            end
            goto .cmd_loop

        // ---- content (transitions BLK_MASK_A -> BLK_MASK_C) ----
        .cmd_content:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.blk_top]
            if t0 == 0 then
                goto .err_unbal
            end
            movi @t1, BlockFrame.SIZE
            t0 *= t1
            t1 = mem64[stack + frame.blocks]
            tmp_r := t0
            tmp_r += t1
            a0:32 = mem32[tmp_r + BlockFrame.kind]
            if a0 ~= BLK_MASK_A then
                goto .err_unbal
            end
            // Must balance push/pop & clip/unclip inside mask alpha block
            t0 = mem64[stack + frame.loc_push]
            if t0 ~= 0 then
                goto .err_unbal
            end
            t0:32 = mem32[ctx + rast.RenderCtx.state_top]
            addr_stack @a0, frame.clip_loc
            t0:32 = mem32[a0 + t0 * 4]
            if t0 ~= 0 then
                goto .err_unbal
            end

            // Switch to BLK_MASK_C, reset state to fresh copy of parent saved_state, switch cur_pixels to content_buf
            a0 = BLK_MASK_C
            mem32[tmp_r + BlockFrame.kind] = a0:32

            t0 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t0 == 0 then
                a2 = rast.Matrix2D.SIZE
            else
                movi @a2, rast.DrawState.SIZE
            end
            a1:32 = mem32[tmp_r + BlockFrame.saved_state]
            a1 *= a2
            t0 = mem64[ctx + rast.RenderCtx.states_ptr]
            a1 += t0                            // parent saved state
            a0 := a1
            a0 += a2                            // active child state slot
            invoke rast.mem_copy

            if is_val == 0 then
                t0 = mem64[tmp_r + BlockFrame.extra2]
                mem64[ctx + rast.RenderCtx.cur_pixels] = t0
                t0 = 0
                mem64[ctx + rast.RenderCtx.cur_clip] = t0
            end
            goto .cmd_loop

        // ---- draw @NAME ----
        .cmd_draw:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            if a2 <u 2 then
                goto .err_ref
            end
            t0 = mem8[a1]
            if t0 ~= 64 then                    // '@'
                goto .err_ref
            end
            a0 := ctx
            a1 += 1
            a2 -= 1
            invoke def_find
            if r0 <s 0 then
                goto .err_ref
            end
            if r1 ~= rast.DEF_BLOCK then
                goto .err_ref
            end
            tmp_r := r0                         // def index

            // Check combined nesting depth <= MAX_NESTING
            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            if t0 >=u rast.MAX_NESTING then
                goto .err_lim
            end

            // In validate_doc (stage_pixels == 0), body was already validated at `define` time!
            t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t1 == 0 then
                goto .cmd_loop
            end
            // If currently validating inside another `define`, body was already validated; skip replay
            if is_val ~= 0 then
                goto .cmd_loop
            end

            t0 += 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32

            // Fetch body_start & body_len from DefEntry[tmp_r]
            t0 := tmp_r
            t0 <<= 6
            t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
            t0 += t1
            a3 = mem64[t0 + rast.DefEntry.data_off]
            a4 = mem64[t0 + rast.DefEntry.data_len]

            // Push BLK_DRAW frame
            t0 = mem64[stack + frame.blk_top]
            t0 += 1
            mem64[stack + frame.blk_top] = t0
            movi @t1, BlockFrame.SIZE
            t0 *= t1
            t1 = mem64[stack + frame.blocks]
            tmp_r := t0
            tmp_r += t1

            a0 = BLK_DRAW
            mem32[tmp_r + BlockFrame.kind] = a0:32
            a0:32 = mem32[ctx + rast.RenderCtx.state_top]
            mem32[tmp_r + BlockFrame.saved_state] = a0:32
            a1 = mem64[stack + frame.loc_push]
            mem32[tmp_r + BlockFrame.saved_push] = a1:32
            a1 = mem64[ctx + rast.RenderCtx.src_len]
            mem64[tmp_r + BlockFrame.extra0] = a1
            a1 = mem64[ctx + rast.RenderCtx.pos]
            mem64[tmp_r + BlockFrame.extra1] = a1
            a1:32 = mem32[ctx + rast.RenderCtx.line]
            mem64[tmp_r + BlockFrame.extra2] = a1

            // Redirect lexer cursor to define body slice [a3 .. a3 + a4)
            mem64[ctx + rast.RenderCtx.pos] = a3
            a4 += a3
            mem64[ctx + rast.RenderCtx.src_len] = a4

            // Push copy of caller's DrawState (restored when slice finishes!)
            a0 += 1
            mem32[ctx + rast.RenderCtx.state_top] = a0:32
            addr_stack @a2, frame.clip_loc
            t1 = 0
            mem32[a2 + a0 * 4] = t1:32
            mem64[stack + frame.loc_push] = t1

            movi @a2, rast.DrawState.SIZE
            a0 := st_r
            a0 += a2
            a1 := st_r
            invoke rast.mem_copy
            goto .cmd_loop

        // ---- image @NAME X Y W H ----
        .cmd_image:
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                goto .err_syn
            end
            a1 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a2:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            if a2 <u 2 then
                goto .err_ref
            end
            t0 = mem8[a1]
            if t0 ~= 64 then
                goto .err_ref
            end
            a0 := ctx
            a1 += 1
            a2 -= 1
            invoke def_find
            if r0 <s 0 then
                goto .err_ref
            end
            if r1 ~= rast.DEF_RASTER then
                goto .err_ref
            end
            tmp_r := r0

            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v0
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v1
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v2
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.v3
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.v2]
            t1 = mem64[stack + frame.v3]
            if t0 <=s 0 then
                goto .err_rng
            end
            if t1 <=s 0 then
                goto .err_rng
            end
            if is_val == 0 then
                mem64[stack + frame.img_args + rast.ImageArgs.def_idx] = tmp_r
                t0 = mem64[stack + frame.v0]
                mem64[stack + frame.img_args + rast.ImageArgs.x] = t0
                t0 = mem64[stack + frame.v1]
                mem64[stack + frame.img_args + rast.ImageArgs.y] = t0
                t0 = mem64[stack + frame.v2]
                mem64[stack + frame.img_args + rast.ImageArgs.w] = t0
                t0 = mem64[stack + frame.v3]
                mem64[stack + frame.img_args + rast.ImageArgs.h] = t0
                a0 := ctx
                addr_stack @a1, frame.img_args
                invoke rast.draw_image_rect
                if r0 == 0 then
                    goto .done
                end
            end
            goto .cmd_loop

        // ---- end (closes BLK_LAYER, BLK_DEFINE, or BLK_MASK_C) ----
        .cmd_end:
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end
            t0 = mem64[stack + frame.blk_top]
            if t0 == 0 then
                goto .err_unbal
            end
            movi @t1, BlockFrame.SIZE
            t0 *= t1
            t1 = mem64[stack + frame.blocks]
            tmp_r := t0
            tmp_r += t1

            // Verify push/pop and clip/unclip balance within closing block
            t0 = mem64[stack + frame.loc_push]
            if t0 ~= 0 then
                goto .err_unbal
            end
            t0:32 = mem32[ctx + rast.RenderCtx.state_top]
            addr_stack @a0, frame.clip_loc
            t0:32 = mem32[a0 + t0 * 4]
            if t0 ~= 0 then
                goto .err_unbal
            end

            a0:32 = mem32[tmp_r + BlockFrame.kind]
            if a0 == BLK_DEFINE then
                // Pop state, restore validate_only, register DEF_BLOCK!
                t0:32 = mem32[tmp_r + BlockFrame.saved_state]
                mem32[ctx + rast.RenderCtx.state_top] = t0:32
                t0:32 = mem32[tmp_r + BlockFrame.saved_push]
                mem64[stack + frame.loc_push] = t0
                t0:32 = mem32[tmp_r + BlockFrame.saved_val]
                mem32[ctx + rast.RenderCtx.validate_only] = t0:32

                // Register define name in defs[] (with body_start .. pos_pre)
                t0 = mem64[tmp_r + BlockFrame.extra0]
                a1:32 := t0:32                  // name_off
                t1 = mem64[ctx + rast.RenderCtx.src_ptr]
                a1 += t1
                a2 := t0
                a2 >>= 32                       // name_len
                a0 := ctx
                a3 = rast.DEF_BLOCK
                invoke def_add
                if r0 <s 0 then
                    r0 = 0
                    goto .done
                end

                t1 = mem64[ctx + rast.RenderCtx.stage_pixels]
                if t1 ~= 0 then
                    t0 := r0
                    t0 <<= 6
                    t1 = mem64[ctx + rast.RenderCtx.defs_ptr]
                    t0 += t1
                    a0 = mem64[tmp_r + BlockFrame.extra1]
                    mem64[t0 + rast.DefEntry.data_off] = a0
                    a1 = mem64[stack + frame.pos_pre]
                    a1 -= a0
                    mem64[t0 + rast.DefEntry.data_len] = a1
                end
            elseif a0 == BLK_LAYER then
                // Capture layer buffer ptr before restoring parent surface
                a1 = mem64[ctx + rast.RenderCtx.cur_pixels]
                mem64[stack + frame.c_buf] = a1

                // Restore parent surface & state
                t0:32 = mem32[tmp_r + BlockFrame.saved_state]
                mem32[ctx + rast.RenderCtx.state_top] = t0:32
                t0:32 = mem32[tmp_r + BlockFrame.saved_push]
                mem64[stack + frame.loc_push] = t0
                t0 = mem64[tmp_r + BlockFrame.saved_pixels]
                mem64[ctx + rast.RenderCtx.cur_pixels] = t0
                t0 = mem64[tmp_r + BlockFrame.saved_clip]
                mem64[ctx + rast.RenderCtx.cur_clip] = t0
                t0 = mem64[tmp_r + BlockFrame.saved_wh]
                mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                t0 >>= 32
                mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                t0 = mem64[tmp_r + BlockFrame.saved_oxy]
                mem32[ctx + rast.RenderCtx.cur_ox] = t0:32
                t0 >>= 32
                mem32[ctx + rast.RenderCtx.cur_oy] = t0:32

                if is_val == 0 then
                    a4 = mem64[tmp_r + BlockFrame.extra0]   // lw | (lh<<16) | (alpha<<32)
                    t0 := a4
                    t0 &= 0xFFFF
                    t1 := a4
                    t1 >>= 16
                    t1 &= 0xFFFF
                    if t0 ~= 0 then
                        if t1 ~= 0 then
                            a0 := ctx
                            a1 = mem64[stack + frame.c_buf]
                            t0 = mem64[tmp_r + BlockFrame.extra1]
                            a2:32 := t0:32                  // x0_d
                            a3 := t0
                            a3 >>= 32                       // y0_d
                            invoke _composite_temp_surface
                        end
                    end
                    t0 = mem64[tmp_r + BlockFrame.arena_mark]
                    mem64[ctx + rast.RenderCtx.arena_pos] = t0
                end
            elseif a0 == BLK_MASK_C then
                // Restore parent surface & state
                t0:32 = mem32[tmp_r + BlockFrame.saved_state]
                mem32[ctx + rast.RenderCtx.state_top] = t0:32
                t0:32 = mem32[tmp_r + BlockFrame.saved_push]
                mem64[stack + frame.loc_push] = t0
                t0 = mem64[tmp_r + BlockFrame.saved_pixels]
                mem64[ctx + rast.RenderCtx.cur_pixels] = t0
                t0 = mem64[tmp_r + BlockFrame.saved_clip]
                mem64[ctx + rast.RenderCtx.cur_clip] = t0
                t0 = mem64[tmp_r + BlockFrame.saved_wh]
                mem32[ctx + rast.RenderCtx.cur_w] = t0:32
                t0 >>= 32
                mem32[ctx + rast.RenderCtx.cur_h] = t0:32
                t0 = mem64[tmp_r + BlockFrame.saved_oxy]
                mem32[ctx + rast.RenderCtx.cur_ox] = t0:32
                t0 >>= 32
                mem32[ctx + rast.RenderCtx.cur_oy] = t0:32

                if is_val == 0 then
                    t0 = mem64[tmp_r + BlockFrame.extra0]   // mask_buf
                    t1 = mem64[tmp_r + BlockFrame.extra2]   // content_buf
                    if t0 ~= 0 then
                        if t1 ~= 0 then
                            // Multiply content alpha by mask alpha across l_w * l_h pixels
                            a0 = mem64[tmp_r + BlockFrame.extra1]
                            a1 := a0
                            a1 >>= 32
                            a1 &= 0xFFFF                    // mw
                            a2 := a0
                            a2 >>= 48
                            a2 &= 0xFFFF                    // mh
                            a3 := a1
                            a3 *= a2                        // total pixels
                            a4 = 0
                            while a4 <u a3 do
                                a5:32 = mem32[t1 + a4 * 4]  // content pixel
                                op_l:32 = mem32[t0 + a4 * 4] // mask pixel
                                op_l >>= 24                 // mask_a
                                op_p := a5
                                op_p >>= 24                 // content_a
                                op_p *= op_l
                                op_p += 128
                                op_l := op_p
                                op_l >>= 8
                                op_p += op_l
                                op_p >>= 8
                                movi @op_l, 0x00FFFFFF
                                a5 &= op_l
                                op_p <<= 24
                                a5 |= op_p
                                mem32[t1 + a4 * 4] = a5:32
                                a4 += 1
                            end

                            // Composite modulated content_buf onto parent with alpha = 255
                            a0 = mem64[tmp_r + BlockFrame.extra1]
                            a2 := a0
                            a2 &= 0xFFFF                    // x0_d
                            a3 := a0
                            a3 >>= 16
                            a3 &= 0xFFFF                    // y0_d
                            a4 := a0
                            a4 >>= 32                       // mw | (mh << 16)
                            movi @t0, 255
                            t0 <<= 32
                            a4 |= t0                        // alpha = 255 in bits 32..39
                            a0 := ctx
                            a1 = mem64[tmp_r + BlockFrame.extra2]
                            invoke _composite_temp_surface
                        end
                    end
                    t0 = mem64[tmp_r + BlockFrame.arena_mark]
                    mem64[ctx + rast.RenderCtx.arena_pos] = t0
                end
            else
                // e.g. `end` directly after `mask` without `content`!
                goto .err_unbal
            end

            t0:32 = mem32[ctx + rast.RenderCtx.nesting_depth]
            t0 -= 1
            mem32[ctx + rast.RenderCtx.nesting_depth] = t0:32
            t0 = mem64[stack + frame.blk_top]
            t0 -= 1
            mem64[stack + frame.blk_top] = t0
            goto .cmd_loop

        // ---- Common Error Exits ----
        .err_syn:
            a0 := ctx
            a1 = rast.ERR_SYNTAX
            invoke rast.set_error
            r0 = 0
            goto .done
        .err_rng:
            a0 := ctx
            a1 = rast.ERR_RANGE
            invoke rast.set_error
            r0 = 0
            goto .done
        .err_lim:
            a0 := ctx
            a1 = rast.ERR_LIMIT
            invoke rast.set_error
            r0 = 0
            goto .done
        .err_unbal:
            a0 := ctx
            a1 = rast.ERR_UNBALANCED
            invoke rast.set_error
            r0 = 0
            goto .done
        .err_ref:
            a0 := ctx
            a1 = rast.ERR_INVALID_REF
            invoke rast.set_error
            r0 = 0
            goto .done
        .err_oom:
            a0 := ctx
            a1 = rast.ERR_OUT_OF_MEMORY
            invoke rast.set_error
            r0 = 0
        .done:
        end
        ret
    end

// ============================================================================
// Document Header Parser, Validator & Transactional Renderer
// ============================================================================

// parse_document(ctx: *RenderCtx, blocks: *BlockFrame) -> ok: u64
// Validates UTF-8/CRLF, parses `gvec 1` and `canvas W H`, sets up base_ctm, runs parse_stream.
parse_document:
    do
        let ctx_in @ abi.arg0, blks_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ls: u8[32], tok: u8[16], tok2: u8[16], cw: i64, ch_v: i64), align 16
            let ctx @ abi.s0, blks @ abi.s1, sx @ abi.s2, sy @ abi.s3
            ctx := ctx_in
            blks := blks_in

            // 1. Strict UTF-8, no BOM, no bare CR, max source/line bytes
            a0 := ctx
            invoke check_utf8_and_crlf
            if r0 == 0 then
                goto .done
            end

            // Reset lexer cursor to byte 0, line 1, col 1
            t0 = 0
            mem64[ctx + rast.RenderCtx.pos] = t0
            t0 = 1
            mem32[ctx + rast.RenderCtx.line] = t0:32
            mem32[ctx + rast.RenderCtx.col] = t0:32

            // 2. First logical line MUST be `gvec 1`
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_next_line
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            a0 = mem64[stack + frame.tok + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok + TokenSpan.len]
            addr @a2, kw_gvec
            a3 = 4
            invoke tok_eq
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok2
            invoke lex_next_tok
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            a0 = mem64[stack + frame.tok2 + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok2 + TokenSpan.len]
            addr @a2, kw_1
            a3 = 1
            invoke tok_eq
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_UNSUPPORTED
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            // 3. Second logical line MUST be `canvas W H` (0 < W, H <= 65536)
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_next_line
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            addr_stack @a0, frame.ls
            addr_stack @a1, frame.tok
            invoke lex_next_tok
            a0 = mem64[stack + frame.tok + TokenSpan.ptr]
            a1:32 = mem32[stack + frame.tok + TokenSpan.len]
            addr @a2, kw_canvas
            a3 = 6
            invoke tok_eq
            if r0 == 0 then
                a0 := ctx
                a1 = rast.ERR_SYNTAX
                invoke rast.set_error
                r0 = 0
                goto .done
            end

            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.cw
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            addr_stack @a2, frame.ch_v
            invoke _parse_num_arg
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            addr_stack @a1, frame.ls
            invoke lex_expect_eol
            if r0 == 0 then
                goto .done
            end

            t0 = mem64[stack + frame.cw]
            t1 = mem64[stack + frame.ch_v]
            if t0 <=s 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            if t1 <=s 0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            movi @a0, rast.MAX_CANVAS_Q16
            if t0 >u a0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            if t1 >u a0 then
                a0 := ctx
                a1 = rast.ERR_RANGE
                invoke rast.set_error
                r0 = 0
                goto .done
            end
            mem64[ctx + rast.RenderCtx.canvas_w] = t0
            mem64[ctx + rast.RenderCtx.canvas_h] = t1

            // 4. Compute canvas -> stage device base_ctm (in render mode)
            a0 := ctx
            a0 += rast.RenderCtx.base_ctm
            invoke rast.mat_identity

            t0 = mem64[ctx + rast.RenderCtx.stage_pixels]
            if t0 ~= 0 then
                // sx = (stage_w << 16) / canvas_w, sy = (stage_h << 16) / canvas_h
                a0:32 = mem32[ctx + rast.RenderCtx.stage_w]
                a0 <<= 16
                a1 = mem64[ctx + rast.RenderCtx.canvas_w]
                invoke math.fixed_div_q16
                if r1 ~= 0 then
                    a0 := ctx
                    a1 = rast.ERR_RANGE
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                sx := r0

                a0:32 = mem32[ctx + rast.RenderCtx.stage_h]
                a0 <<= 16
                a1 = mem64[ctx + rast.RenderCtx.canvas_h]
                invoke math.fixed_div_q16
                if r1 ~= 0 then
                    a0 := ctx
                    a1 = rast.ERR_RANGE
                    invoke rast.set_error
                    r0 = 0
                    goto .done
                end
                sy := r0

                t0:32 = mem32[ctx + rast.RenderCtx.flags]
                t0 &= rast.RENDER_STRETCH
                if t0 ~= 0 then
                    mem64[ctx + rast.RenderCtx.base_ctm + rast.Matrix2D.a] = sx
                    mem64[ctx + rast.RenderCtx.base_ctm + rast.Matrix2D.d] = sy
                else
                    // Uniform aspect-preserving centered fit (Spec 13 §3)
                    if sy <u sx then
                        sx := sy
                    end
                    mem64[ctx + rast.RenderCtx.base_ctm + rast.Matrix2D.a] = sx
                    mem64[ctx + rast.RenderCtx.base_ctm + rast.Matrix2D.d] = sx

                    // tx = ((stage_w << 16) - canvas_w * sx) / 2
                    a0 = mem64[ctx + rast.RenderCtx.canvas_w]
                    a1 := sx
                    invoke math.fixed_mul_q16
                    t0:32 = mem32[ctx + rast.RenderCtx.stage_w]
                    t0 <<= 16
                    t0 -= r0
                    t0 >>>= 1
                    mem64[ctx + rast.RenderCtx.base_ctm + rast.Matrix2D.e] = t0

                    // ty = ((stage_h << 16) - canvas_h * sx) / 2
                    a0 = mem64[ctx + rast.RenderCtx.canvas_h]
                    a1 := sx
                    invoke math.fixed_mul_q16
                    t0:32 = mem32[ctx + rast.RenderCtx.stage_h]
                    t0 <<= 16
                    t0 -= r0
                    t0 >>>= 1
                    mem64[ctx + rast.RenderCtx.base_ctm + rast.Matrix2D.f] = t0
                end
            end

            // 5. Parse & execute drawing command stream
            a0 := ctx
            a1 := blks
            invoke parse_stream
        .done:
        end
        ret
    end

// Chained stack-frame helpers for validate_doc so every frame stays <= 3072 B (AArch64 safe!)
_validate_s3:
    do
        let ctx_in @ abi.arg0, blks_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0

        // 34 * 48 B = 1632 B CTM stack on stack
        frame save abi.lr, abi.s0, abi.s1, locals(ctms: u8[1632]), align 16
            let ctx @ abi.s0, blks @ abi.s1
            ctx := ctx_in
            blks := blks_in

            addr_stack @a0, frame.ctms
            mem64[ctx + rast.RenderCtx.states_ptr] = a0
            invoke rast.mat_identity

            a0 := ctx
            a1 := blks
            invoke parse_document
        end
        ret
    end

_validate_s2:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0

        // 34 * 80 B = 2720 B BlockFrame stack on stack
        frame save abi.lr, locals(blks: u8[2720]), align 16
            a0 := ctx_in
            addr_stack @a1, frame.blks
            invoke _validate_s3
        end
        ret
    end

// validate_doc(src_ptr: *const u8, src_len: u64, out_diag: *Diagnostic) -> err: u64
validate_doc:
    do
        let src_in @ abi.arg0, slen_in @ abi.arg1, diag_in @ abi.arg2
        let a0 @ abi.arg0
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if diag_in ~= 0 then
            t0 = 0
            mem64[diag_in + 0] = t0
            mem64[diag_in + 8] = t0
        end
        if src_in == 0 then
            if diag_in ~= 0 then
                t0 = rast.ERR_BAD_ARG
                mem32[diag_in + rast.Diagnostic.error_code] = t0:32
            end
            r0 = rast.ERR_BAD_ARG
            ret
        end

        // RenderCtx (448 B) + 384 * 8 B compact defs table (3072 B) = 3520 B (<= 3900 B AArch64 safe!)
        frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(ctx_buf: u8[448], defs_buf: u8[3072]), align 16
            let diag @ abi.s0, src_s @ abi.s1, slen_s @ abi.s2
            diag := diag_in
            src_s := src_in
            slen_s := slen_in

            // Zero RenderCtx
            addr_stack @a0, frame.ctx_buf
            t0 = 0
            t1 = 0
            while t1 <u rast.RenderCtx.SIZE do
                mem64[a0 + t1] = t0
                t1 += 8
            end

            mem64[a0 + rast.RenderCtx.src_ptr] = src_s
            mem64[a0 + rast.RenderCtx.src_len] = slen_s
            t0 = 1
            mem32[a0 + rast.RenderCtx.validate_only] = t0:32
            mem32[a0 + rast.RenderCtx.line] = t0:32
            mem32[a0 + rast.RenderCtx.col] = t0:32

            addr_stack @t1, frame.defs_buf
            mem64[a0 + rast.RenderCtx.defs_ptr] = t1
            movi @t0, 384
            mem32[a0 + rast.RenderCtx.defs_cap] = t0:32

            invoke _validate_s2

            if r0 ~= 0 then
                r0 = rast.ERR_OK
            else
                addr_stack @a0, frame.ctx_buf
                t0:32 = mem32[a0 + rast.RenderCtx.err_code]
                if t0 == 0 then
                    t0 = rast.ERR_SYNTAX
                end
                if diag ~= 0 then
                    mem32[diag + rast.Diagnostic.error_code] = t0:32
                    t1:32 = mem32[a0 + rast.RenderCtx.err_line]
                    mem32[diag + rast.Diagnostic.line] = t1:32
                    t1:32 = mem32[a0 + rast.RenderCtx.err_col]
                    mem32[diag + rast.Diagnostic.column] = t1:32
                end
                r0 := t0
            end
        end
        ret
    end

// render_doc(surface: *BlitSurface, spec: *const RenderSpec) -> err: u64
// 100% Transactional: renders into scratch-carved staging RGBA buffer, and ONLY composites
// onto destination `surface` if the entire document succeeds with err == 0!
render_doc:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end
        // Zero optional Diagnostic upfront
        t0 = mem64[spec_in + rast.RenderSpec.out_diag]
        if t0 ~= 0 then
            t1 = 0
            mem64[t0 + 0] = t1
            mem64[t0 + 8] = t1
        end
        if surf_in == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end
        t0 = mem64[surf_in + blit.BlitSurface.pixels]
        if t0 == 0 then
            r0 = rast.ERR_BAD_ARG
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u64, spec: u64, diag: u64, src_p: u64, src_l: u64, dst_x: i64, dst_y: i64, dst_w: u64, dst_h: u64, blks: u64, cx0: i64, cy0: i64, cx1: i64, cy1: i64, py: i64, px: i64), align 16
            let ctx @ abi.s0, ar_base @ abi.s1, ar_end @ abi.s2, stage_p @ abi.s3, d_pix @ abi.s4, d_str @ abi.s5

            mem64[stack + frame.surf] = surf_in
            mem64[stack + frame.spec] = spec_in
            t0 = mem64[spec_in + rast.RenderSpec.out_diag]
            mem64[stack + frame.diag] = t0

            t0 = mem64[spec_in + rast.RenderSpec.src_ptr]
            if t0 == 0 then
                r0 = rast.ERR_BAD_ARG
                goto .ret_err
            end
            mem64[stack + frame.src_p] = t0
            t0 = mem64[spec_in + rast.RenderSpec.src_len]
            mem64[stack + frame.src_l] = t0

            // Validate target dimensions (Spec 13 §11: 1..8192 per axis, <= 16,777,216 pixels)
            t0:32 = mem32[spec_in + rast.RenderSpec.dst_x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.dst_x] = t0
            t0:32 = mem32[spec_in + rast.RenderSpec.dst_y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.dst_y] = t0

            t0:32 = mem32[spec_in + rast.RenderSpec.dst_width]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[spec_in + rast.RenderSpec.dst_height]
            t1 <<= 32
            t1 >>>= 32
            if t0 <=s 0 then
                r0 = rast.ERR_RANGE
                goto .ret_err
            end
            if t1 <=s 0 then
                r0 = rast.ERR_RANGE
                goto .ret_err
            end
            movi @a0, rast.MAX_TARGET_DIM
            if t0 >u a0 then
                r0 = rast.ERR_LIMIT
                goto .ret_err
            end
            if t1 >u a0 then
                r0 = rast.ERR_LIMIT
                goto .ret_err
            end
            a1 := t0
            a1 *= t1
            movi @a0, rast.MAX_TARGET_PIXELS
            if a1 >u a0 then
                r0 = rast.ERR_LIMIT
                goto .ret_err
            end
            mem64[stack + frame.dst_w] = t0
            mem64[stack + frame.dst_h] = t1

            // Setup 8-byte aligned scratch arena [ar_base .. ar_end)
            a0 = mem64[stack + frame.spec]
            ar_base = mem64[a0 + rast.RenderSpec.scratch_ptr]
            t0 = mem64[a0 + rast.RenderSpec.scratch_len]
            if ar_base == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            ar_end := ar_base
            ar_end += t0
            if ar_end <u ar_base then
                r0 = rast.ERR_BAD_ARG
                goto .ret_err
            end
            ar_base += 7
            ar_base &= -8
            if ar_base >=u ar_end then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end

            // Optional raw-deflate decompression (flags & RENDER_DEFLATE) into start of arena!
            t0:32 = mem32[a0 + rast.RenderSpec.flags]
            t0 &= rast.RENDER_DEFLATE
            if t0 ~= 0 then
                t1 := ar_end
                t1 -= ar_base
                movi @a0, deflate.DEFLATE_SCRATCH_BYTES + 64
                if t1 <u a0 then
                    r0 = rast.ERR_OUT_OF_MEMORY
                    goto .ret_err
                end
                // Put 8 KiB deflate scratch at top of arena so inflated output starts cleanly at ar_base!
                a4 := ar_end
                movi @a0, deflate.DEFLATE_SCRATCH_BYTES
                a4 -= a0
                a4 &= -8
                a3 := a4
                a3 -= ar_base                   // dst_cap
                movi @a0, rast.MAX_SOURCE_BYTES
                if a3 >u a0 then
                    a3 := a0
                end
                a0 = mem64[stack + frame.src_p]
                a1 = mem64[stack + frame.src_l]
                a2 := ar_base
                invoke deflate.deflate_decompress
                if r1 == 0 then
                    r0 = rast.ERR_SYNTAX
                    goto .ret_err
                end
                mem64[stack + frame.src_p] = ar_base
                mem64[stack + frame.src_l] = r0
                ar_base += r0
                ar_base += 7
                ar_base &= -8
            end

            // Carve RenderCtx (448 B) at ar_base
            t0 := ar_end
            t0 -= ar_base
            if t0 <u rast.RenderCtx.SIZE then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            ctx := ar_base
            ar_base += rast.RenderCtx.SIZE
            t0 = 0
            t1 = 0
            while t1 <u rast.RenderCtx.SIZE do
                mem64[ctx + t1] = t0
                t1 += 8
            end

            mem64[ctx + rast.RenderCtx.arena_base] = ar_base
            mem64[ctx + rast.RenderCtx.arena_pos] = ar_base
            mem64[ctx + rast.RenderCtx.arena_end] = ar_end
            t0 = mem64[stack + frame.src_p]
            mem64[ctx + rast.RenderCtx.src_ptr] = t0
            t0 = mem64[stack + frame.src_l]
            mem64[ctx + rast.RenderCtx.src_len] = t0
            a0 = mem64[stack + frame.spec]
            t0:32 = mem32[a0 + rast.RenderSpec.tint_argb]
            mem32[ctx + rast.RenderCtx.tint_argb] = t0:32
            t0:32 = mem32[a0 + rast.RenderSpec.flags]
            mem32[ctx + rast.RenderCtx.flags] = t0:32
            t0 = 1
            mem32[ctx + rast.RenderCtx.line] = t0:32
            mem32[ctx + rast.RenderCtx.col] = t0:32

            // Allocate staging surface (dst_w * dst_h * 4 bytes, zeroed = transparent!)
            a1 = mem64[stack + frame.dst_w]
            t0 = mem64[stack + frame.dst_h]
            a1 *= t0
            a1 <<= 2
            a0 := ctx
            invoke rast.arena_alloc_zero
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            stage_p := r0
            mem64[ctx + rast.RenderCtx.stage_pixels] = stage_p
            mem64[ctx + rast.RenderCtx.cur_pixels] = stage_p
            t0 = mem64[stack + frame.dst_w]
            mem32[ctx + rast.RenderCtx.stage_w] = t0:32
            mem32[ctx + rast.RenderCtx.cur_w] = t0:32
            t0 = mem64[stack + frame.dst_h]
            mem32[ctx + rast.RenderCtx.stage_h] = t0:32
            mem32[ctx + rast.RenderCtx.cur_h] = t0:32

            // Allocate state stack (34 * 416 B), clip stack (34 * 16 B), block stack (34 * 80 B)
            a0 := ctx
            movi @a1, 34 * rast.DrawState.SIZE
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.states_ptr] = r0
            a0 := r0
            invoke rast.state_init_default

            a0 := ctx
            movi @a1, 34 * rast.ClipEntry.SIZE
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.clips_ptr] = r0

            a0 := ctx
            movi @a1, 34 * BlockFrame.SIZE
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[stack + frame.blks] = r0

            // Size defs/stops/pts/ctrs/edges tables smartly from remaining scratch space!
            t0 = mem64[ctx + rast.RenderCtx.arena_end]
            t1 = mem64[ctx + rast.RenderCtx.arena_pos]
            t0 -= t1                            // remaining bytes
            movi @t1, 1572864                   // >= 1.5 MiB remaining -> full 4096 defs + big geometry buffers
            if t0 >=u t1 then
                movi @a1, 4096
                mem32[ctx + rast.RenderCtx.defs_cap] = a1:32
                movi @a1, 4096
                mem32[ctx + rast.RenderCtx.stops_cap] = a1:32
                movi @a1, 16384
                mem32[ctx + rast.RenderCtx.pts_cap] = a1:32
                movi @a1, 1024
                mem32[ctx + rast.RenderCtx.ctrs_cap] = a1:32
                movi @a1, 16384
                mem32[ctx + rast.RenderCtx.edges_cap] = a1:32
            else
                movi @a1, 256
                mem32[ctx + rast.RenderCtx.defs_cap] = a1:32
                movi @a1, 1024
                mem32[ctx + rast.RenderCtx.stops_cap] = a1:32
                movi @a1, 4096
                mem32[ctx + rast.RenderCtx.pts_cap] = a1:32
                movi @a1, 512
                mem32[ctx + rast.RenderCtx.ctrs_cap] = a1:32
                movi @a1, 4096
                mem32[ctx + rast.RenderCtx.edges_cap] = a1:32
            end

            a0 := ctx
            a1:32 = mem32[ctx + rast.RenderCtx.defs_cap]
            a1 <<= 6
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.defs_ptr] = r0

            a0 := ctx
            a1:32 = mem32[ctx + rast.RenderCtx.stops_cap]
            a1 <<= 4
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.stops_ptr] = r0

            a0 := ctx
            a1:32 = mem32[ctx + rast.RenderCtx.pts_cap]
            a1 <<= 4
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.pts_ptr] = r0

            a0 := ctx
            a1:32 = mem32[ctx + rast.RenderCtx.ctrs_cap]
            a1 <<= 4
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.ctrs_ptr] = r0

            a0 := ctx
            a1:32 = mem32[ctx + rast.RenderCtx.edges_cap]
            a1 <<= 4
            invoke rast.arena_alloc
            if r0 == 0 then
                r0 = rast.ERR_OUT_OF_MEMORY
                goto .ret_err
            end
            mem64[ctx + rast.RenderCtx.edges_ptr] = r0

            // Execute full GVEC v1 document into staging surface!
            a0 := ctx
            a1 = mem64[stack + frame.blks]
            invoke parse_document
            if r0 == 0 then
                t0:32 = mem32[ctx + rast.RenderCtx.err_code]
                if t0 == 0 then
                    t0 = rast.ERR_SYNTAX
                end
                t1 = mem64[stack + frame.diag]
                if t1 ~= 0 then
                    mem32[t1 + rast.Diagnostic.error_code] = t0:32
                    a0:32 = mem32[ctx + rast.RenderCtx.err_line]
                    mem32[t1 + rast.Diagnostic.line] = a0:32
                    a0:32 = mem32[ctx + rast.RenderCtx.err_col]
                    mem32[t1 + rast.Diagnostic.column] = a0:32
                end
                r0 := t0
                goto .done
            end

            // SUCCESS! Atomic transactional publication: composite stage_p -> destination surface!
            a0 = mem64[stack + frame.surf]
            d_pix = mem64[a0 + blit.BlitSurface.pixels]
            d_str:32 = mem32[a0 + blit.BlitSurface.stride_px]

            // Clamped clip bounds of destination surface
            t0:32 = mem32[a0 + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            mem64[stack + frame.cx0] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            mem64[stack + frame.cy0] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_x1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[a0 + blit.BlitSurface.width]
            if t0 >s t1 then
                t0 := t1
            end
            mem64[stack + frame.cx1] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_y1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[a0 + blit.BlitSurface.height]
            if t0 >s t1 then
                t0 := t1
            end
            mem64[stack + frame.cy1] = t0

            t0 = 0
            mem64[stack + frame.py] = t0
            t1 = mem64[stack + frame.dst_h]
            while t0 <s t1 do
                a2 = mem64[stack + frame.dst_y]
                a2 += t0                        // target y
                a3 = mem64[stack + frame.cy0]
                if a2 <s a3 then
                    goto .pub_ny
                end
                a3 = mem64[stack + frame.cy1]
                if a2 >=s a3 then
                    goto .pub_ny
                end

                a0 = 0
                mem64[stack + frame.px] = a0
                a1 = mem64[stack + frame.dst_w]
                while a0 <s a1 do
                    // Source pixel from staging buffer
                    t0 = mem64[stack + frame.py]
                    t0 *= a1
                    t0 += a0
                    t0 <<= 2
                    a1:32 = mem32[stage_p + t0]
                    t0 := a1
                    t0 >>= 24
                    if t0 == 0 then
                        goto .pub_nx
                    end

                    a3 = mem64[stack + frame.dst_x]
                    a3 += a0                    // target x
                    t0 = mem64[stack + frame.cx0]
                    if a3 <s t0 then
                        goto .pub_nx
                    end
                    t0 = mem64[stack + frame.cx1]
                    if a3 >=s t0 then
                        goto .pub_nx
                    end

                    // Destination offset = (target_y * d_str + target_x) * 4
                    a2 = mem64[stack + frame.dst_y]
                    t0 = mem64[stack + frame.py]
                    a2 += t0
                    a2 *= d_str
                    a2 += a3
                    a2 <<= 2
                    a0:32 = mem32[d_pix + a2]
                    a2 = 255
                    invoke color.blend_linear_over
                    a4 := r0

                    a2 = mem64[stack + frame.dst_y]
                    t0 = mem64[stack + frame.py]
                    a2 += t0
                    a2 *= d_str
                    t1 = mem64[stack + frame.dst_x]
                    a3 = mem64[stack + frame.px]
                    t1 += a3
                    a2 += t1
                    a2 <<= 2
                    mem32[d_pix + a2] = a4:32

                .pub_nx:
                    a0 = mem64[stack + frame.px]
                    a0 += 1
                    mem64[stack + frame.px] = a0
                    a1 = mem64[stack + frame.dst_w]
                end
            .pub_ny:
                t0 = mem64[stack + frame.py]
                t0 += 1
                mem64[stack + frame.py] = t0
                t1 = mem64[stack + frame.dst_h]
            end

            r0 = rast.ERR_OK
            goto .done

        .ret_err:
            t1 = mem64[stack + frame.diag]
            if t1 ~= 0 then
                mem32[t1 + rast.Diagnostic.error_code] = r0:32
            end
        .done:
        end
        ret
    end

end
