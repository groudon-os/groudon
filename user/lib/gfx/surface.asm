// user/lib/gfx/surface.asm — Clipped 2D Surface Primitives, 16x AA SDF Rounded Boxes & Retina Blitter
// Dependencies: std/gfx/blit.asm, user/lib/gfx/math.asm, user/lib/gfx/color.asm
// Zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import, 100% PIC (`sysv_x64` + `aapcs64`).
// Reuses `blit.BlitSurface` and `blit.*` directly with zero duplication.
// Regions: text

import "std/gfx/blit.asm" as blit
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color

if_arch x86
    bits 64
end

// ============================================================================
// Constants & Caller-Owned Structs
// ============================================================================

BLIT_FLAG_PREMUL   = 1
BLIT_FLAG_BILINEAR = 2

// Rounded / bordered box specification (40 bytes, align 4)
struct RoundedBoxSpec, layout=c
    x:               i32    // +0   box left coordinate
    y:               i32    // +4   box top coordinate
    width:           i32    // +8   box width in pixels
    height:          i32    // +12  box height in pixels
    radius_px:       i32    // +16  outer corner radius in pixels
    _pad:            i32    // +20  reserved (0)
    fill_top:        u32    // +24  straight ARGB8888 top gradient stop
    fill_bottom:     u32    // +28  straight ARGB8888 bottom gradient stop
    border_color:    u32    // +32  straight ARGB8888 1px outer border (0 = none)
    highlight_color: u32    // +36  straight ARGB8888 1px inner top highlight (0 = none)
end

assert RoundedBoxSpec.SIZE            == 40
assert RoundedBoxSpec.ALIGN           == 4
assert RoundedBoxSpec.x               == 0
assert RoundedBoxSpec.y               == 4
assert RoundedBoxSpec.width           == 8
assert RoundedBoxSpec.height          == 12
assert RoundedBoxSpec.radius_px       == 16
assert RoundedBoxSpec._pad            == 20
assert RoundedBoxSpec.fill_top        == 24
assert RoundedBoxSpec.fill_bottom     == 28
assert RoundedBoxSpec.border_color    == 32
assert RoundedBoxSpec.highlight_color == 36

// Destination-anchored Retina / CSD blit specification (48 bytes, align 8)
struct RetinaBlitSpec, layout=c
    src_pixels:    u64      // +0   *const u32 source pixel buffer
    src_width:     u32      // +8   source width in pixels
    src_height:    u32      // +12  source height in pixels
    src_stride_px: u32      // +16  source row stride in pixels (>= src_width)
    dst_x:         i32      // +20  destination left coordinate
    dst_y:         i32      // +24  destination top coordinate
    dst_width:     i32      // +28  destination width in pixels
    dst_height:    i32      // +32  destination height in pixels
    corner_radius: i32      // +36  optional destination AA rounded corner radius (0 = square)
    flags:         u32      // +40  BLIT_FLAG_PREMUL (1) | BLIT_FLAG_BILINEAR (2)
    _pad:          u32      // +44  explicit tail padding
end

assert RetinaBlitSpec.SIZE          == 48
assert RetinaBlitSpec.ALIGN         == 8
assert RetinaBlitSpec.src_pixels    == 0
assert RetinaBlitSpec.src_width     == 8
assert RetinaBlitSpec.src_height    == 12
assert RetinaBlitSpec.src_stride_px == 16
assert RetinaBlitSpec.dst_x         == 20
assert RetinaBlitSpec.dst_y         == 24
assert RetinaBlitSpec.dst_width     == 28
assert RetinaBlitSpec.dst_height    == 32
assert RetinaBlitSpec.corner_radius == 36
assert RetinaBlitSpec.flags         == 40

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

// Internal: 4x4 SSAA concentric corner coverage for pixel (lx, ly) in [0, r) x [0, r)
// Returns (outer_hits: 0..16, inner_hits: 0..16)
contract _corner_hits16
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 112
    stack_net 0
end

// Internal shared implementation for draw_rounded_box / draw_bordered_box
contract _draw_box_impl
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

// draw_rounded_box(surf: *BlitSurface, spec: *RoundedBoxSpec)
contract draw_rounded_box
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

// draw_bordered_box(surf: *BlitSurface, spec: *RoundedBoxSpec)
contract draw_bordered_box
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

// draw_line_segment(surf: *BlitSurface, x0_q4: i32, y0_q4: i32, x1_q4: i32, y1_q4: i32, thickness_q4: i32, argb: u32)
// 7-argument C-ABI routine: argb passed in w6 (aapcs64) or [rsp+8] (sysv_x64).
contract draw_line_segment
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

// blit_retina(surf: *BlitSurface, spec: *RetinaBlitSpec)
contract blit_retina
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 768
    stack_net 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// _corner_hits16(arg0=lx, arg1=ly, arg2=radius, arg3=inner_r) -> (ret0=outer_hits, ret1=inner_hits)
// Evaluates 16 subpixel centers at (8*lx + 2*sx + 1, 8*ly + 2*sy + 1) against concentric circles
// centered at (8*radius, 8*radius) with radii (8*radius) and (8*inner_r).
_corner_hits16:
    do
        let lx @ abi.arg0, ly @ abi.arg1, rad @ abi.arg2, in_r @ abi.arg3
        let out_h @ abi.ret0, in_h @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(r8: u64, r2_out: u64, r2_in: u64, has_in: u64, base_x8: u64, base_y8: u64), align 16
            let sy @ abi.s0, sx @ abi.s1, oh @ abi.s2, ih @ abi.s3, dy2 @ abi.s4, cur_x8 @ abi.s5

            // r8 = 8 * rad; r2_out = r8^2
            t0 := rad
            t0 <<= 3
            mem64[stack + frame.r8] = t0
            t1 := t0
            t1 *= t0
            mem64[stack + frame.r2_out] = t1

            if in_r >s 0 then
                t0 := in_r
                t0 <<= 3
                t0 *= t0
                mem64[stack + frame.r2_in] = t0
                t1 = 1
                mem64[stack + frame.has_in] = t1
            else
                t0 = 0
                mem64[stack + frame.r2_in] = t0
                mem64[stack + frame.has_in] = t0
            end

            t0 := lx
            t0 <<= 3
            t0 += 1
            mem64[stack + frame.base_x8] = t0

            t0 := ly
            t0 <<= 3
            t0 += 1
            mem64[stack + frame.base_y8] = t0

            oh = 0
            ih = 0
            sy = 0
            while sy <u 4 do
                // dy8 = r8 - (base_y8 + 2*sy)
                t0 = mem64[stack + frame.base_y8]
                t1 := sy
                t1 <<= 1
                t0 += t1
                t1 = mem64[stack + frame.r8]
                t1 -= t0
                dy2 := t1
                dy2 *= t1

                cur_x8 = mem64[stack + frame.base_x8]
                sx = 0
                while sx <u 4 do
                    t1 = mem64[stack + frame.r8]
                    t1 -= cur_x8
                    t1 *= t1
                    t1 += dy2
                    t0 = mem64[stack + frame.r2_out]
                    if t1 <=u t0 then
                        oh += 1
                        t0 = mem64[stack + frame.has_in]
                        if t0 ~= 0 then
                            t0 = mem64[stack + frame.r2_in]
                            if t1 <=u t0 then
                                ih += 1
                            end
                        end
                    end
                    cur_x8 += 2
                    sx += 1
                end
                sy += 1
            end

            out_h := oh
            in_h := ih
        end
        ret
    end

// _draw_box_impl(arg0=surf, arg1=spec, arg2=include_decor)
_draw_box_impl:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1, decor_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u64, pixels: u64, stride: u64, bx: u64, by: u64, bw: u64, bh: u64, rad: u64, fill_top: u64, fill_bot: u64, border_c: u64, hi_c: u64, decor: u64, x0: u64, y0: u64, x1: u64, y1: u64, row_fill: u64, row_hi_pre: u64, row_is_opaque: u64, py: u64, rx: u64, ry: u64, dst_ptr: u64, out_h: u64, in_h: u64), align 16
            let px @ abi.s0, x1_r @ abi.s1, rad_r @ abi.s2, bw_r @ abi.s3, bh_r @ abi.s4, cur_px @ abi.s5

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.surf] = surf_in
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.stride] = t0
            mem64[stack + frame.decor] = decor_in

            // Load spec fields (sign-extend i32 dimensions/coords)
            t0:32 = mem32[spec_in + RoundedBoxSpec.x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.bx] = t0

            t0:32 = mem32[spec_in + RoundedBoxSpec.y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.by] = t0

            bw_r:32 = mem32[spec_in + RoundedBoxSpec.width]
            bw_r <<= 32
            bw_r >>>= 32
            if bw_r <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bw] = bw_r

            bh_r:32 = mem32[spec_in + RoundedBoxSpec.height]
            bh_r <<= 32
            bh_r >>>= 32
            if bh_r <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bh] = bh_r

            rad_r:32 = mem32[spec_in + RoundedBoxSpec.radius_px]
            rad_r <<= 32
            rad_r >>>= 32
            if rad_r <s 0 then
                rad_r = 0
            end
            t0 := bw_r
            if bh_r <s t0 then
                t0 := bh_r
            end
            t0 >>= 1
            if rad_r >s t0 then
                rad_r := t0
            end
            mem64[stack + frame.rad] = rad_r

            t0:32 = mem32[spec_in + RoundedBoxSpec.fill_top]
            mem64[stack + frame.fill_top] = t0
            t0:32 = mem32[spec_in + RoundedBoxSpec.fill_bottom]
            mem64[stack + frame.fill_bot] = t0
            if decor_in ~= 0 then
                t0:32 = mem32[spec_in + RoundedBoxSpec.border_color]
                mem64[stack + frame.border_c] = t0
                t0:32 = mem32[spec_in + RoundedBoxSpec.highlight_color]
                mem64[stack + frame.hi_c] = t0
            else
                t0 = 0
                mem64[stack + frame.border_c] = t0
                mem64[stack + frame.hi_c] = t0
            end

            // Intersect [bx, bx+bw) x [by, by+bh) with surf clip bounds clamped to [0..width/height]
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.bx]
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.x0] = t0

            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[surf_in + blit.BlitSurface.width]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.bx]
            t1 += bw_r
            if t1 <s t0 then
                t0 := t1
            end
            x1_r := t0
            mem64[stack + frame.x1] = x1_r

            t0 = mem64[stack + frame.x0]
            if t0 >=s x1_r then
                goto .ret
            end

            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.by]
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.y0] = t0

            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[surf_in + blit.BlitSurface.height]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.by]
            t1 += bh_r
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.y1] = t0

            t1 = mem64[stack + frame.y0]
            if t1 >=s t0 then
                goto .ret
            end

            // Scanline loop: py from y0 to y1 - 1
            mem64[stack + frame.py] = t1
            while t1 <s t0 do
                // ry = py - by
                t0 = mem64[stack + frame.by]
                t1 -= t0
                mem64[stack + frame.ry] = t1

                // Compute vertical gradient color for this row once
                a0 = mem64[stack + frame.fill_top]
                a1 = mem64[stack + frame.fill_bot]
                if a0 == a1 then
                    mem64[stack + frame.row_fill] = a0
                elseif bh_r <=s 1 then
                    mem64[stack + frame.row_fill] = a0
                else
                    // t_u16 = (ry * 65535 + ((bh - 1) >> 1)) / (bh - 1)
                    movi @a0, 65535
                    a0 *= t1
                    a1 := bh_r
                    a1 -= 1
                    t0 := a1
                    t0 >>= 1
                    a0 += t0
                    invoke math.divide_unsigned_64
                    a2 := res
                    a0 = mem64[stack + frame.fill_top]
                    a1 = mem64[stack + frame.fill_bot]
                    invoke color.lerp_linear_rgb
                    mem64[stack + frame.row_fill] = res
                end

                // Track whether row_fill is fully opaque (alpha == 0xFF)
                t0 = mem64[stack + frame.row_fill]
                t0 >>= 24
                t0 &= 0xFF
                if t0 == 255 then
                    t1 = 1
                else
                    t1 = 0
                end
                mem64[stack + frame.row_is_opaque] = t1

                // Precompute blended highlight pixel if ry == 1 and opaque fill and highlight != 0
                t0 = mem64[stack + frame.ry]
                if t0 == 1 then
                    t0 = mem64[stack + frame.hi_c]
                    if t0 ~= 0 then
                        if t1 ~= 0 then
                            a0 = mem64[stack + frame.row_fill]
                            a1 := t0
                            a2 = 255
                            invoke color.blend_linear_over
                            mem64[stack + frame.row_hi_pre] = res
                        end
                    end
                end

                // Compute base pixel pointer for (x0, py)
                t0 = mem64[stack + frame.py]
                t1 = mem64[stack + frame.stride]
                t0 *= t1
                px = mem64[stack + frame.x0]
                t0 += px
                t0 <<= 2
                t1 = mem64[stack + frame.pixels]
                t1 += t0
                mem64[stack + frame.dst_ptr] = t1

                x1_r = mem64[stack + frame.x1]
                while px <s x1_r do
                    // rx = px - bx
                    t0 = mem64[stack + frame.bx]
                    t1 := px
                    t1 -= t0
                    mem64[stack + frame.rx] = t1

                    // Determine if pixel is in one of the 4 r x r corner zones
                    // Compute mirrored corner coords lx, ly; set out_h/in_h
                    t0 = mem64[stack + frame.ry]
                    a0 = 0
                    a1 = 0
                    // Check if ry < rad or ry >= bh - rad
                    a2 = 0              // in_corner_y flag
                    if rad_r >s 0 then
                        if t0 <s rad_r then
                            a2 = 1
                            a1 := t0    // ly = ry
                        else
                            a3 := bh_r
                            a3 -= rad_r
                            if t0 >=s a3 then
                                a2 = 1
                                a1 := bh_r
                                a1 -= 1
                                a1 -= t0    // ly = bh - 1 - ry
                            end
                        end
                    end

                    a3 = 0              // in_corner flag
                    if a2 ~= 0 then
                        // Also check rx < rad or rx >= bw - rad
                        if t1 <s rad_r then
                            a3 = 1
                            a0 := t1    // lx = rx
                        else
                            a2 := bw_r
                            a2 -= rad_r
                            if t1 >=s a2 then
                                a3 = 1
                                a0 := bw_r
                                a0 -= 1
                                a0 -= t1    // lx = bw - 1 - rx
                            end
                        end
                    end

                    if a3 ~= 0 then
                        // Corner pixel: compute 16x concentric SDF hits
                        a2 := rad_r
                        a3 := rad_r
                        a3 -= 1
                        t0 = mem64[stack + frame.decor]
                        if t0 == 0 then
                            a3 = 0
                        end
                        invoke _corner_hits16
                        mem64[stack + frame.out_h] = res
                        mem64[stack + frame.in_h] = res1
                    else
                        // Non-corner pixel: outer_hits = 16; inner_hits = 0 on outer 1px edge else 16
                        t0 = 16
                        mem64[stack + frame.out_h] = t0
                        a0 = mem64[stack + frame.decor]
                        if a0 == 0 then
                            mem64[stack + frame.in_h] = t0
                        else
                            // Check if rx == 0 || rx == bw - 1 || ry == 0 || ry == bh - 1
                            a1 = 0
                            t1 = mem64[stack + frame.rx]
                            if t1 == 0 then
                                a1 = 1
                            end
                            t0 := bw_r
                            t0 -= 1
                            if t1 == t0 then
                                a1 = 1
                            end
                            t1 = mem64[stack + frame.ry]
                            if t1 == 0 then
                                a1 = 1
                            end
                            t0 := bh_r
                            t0 -= 1
                            if t1 == t0 then
                                a1 = 1
                            end
                            if a1 ~= 0 then
                                t0 = 0
                                mem64[stack + frame.in_h] = t0
                            else
                                t0 = 16
                                mem64[stack + frame.in_h] = t0
                            end
                        end
                    end

                    // Composite this pixel based on out_h and in_h
                    t0 = mem64[stack + frame.out_h]
                    if t0 ~= 0 then
                        t1 = mem64[stack + frame.in_h]
                        // Fast path: full interior (out_h == 16 && in_h == 16) and opaque row_fill
                        if t0 == 16 then
                            if t1 == 16 then
                                a0 = mem64[stack + frame.row_is_opaque]
                                if a0 ~= 0 then
                                    a1 = mem64[stack + frame.ry]
                                    if a1 == 1 then
                                        a2 = mem64[stack + frame.hi_c]
                                        if a2 ~= 0 then
                                            a0 = mem64[stack + frame.row_hi_pre]
                                        else
                                            a0 = mem64[stack + frame.row_fill]
                                        end
                                    else
                                        a0 = mem64[stack + frame.row_fill]
                                    end
                                    t1 = mem64[stack + frame.dst_ptr]
                                    mem32[t1] = a0:32
                                    goto .next_px
                                end
                            end
                        end

                        // General compositing path:
                        // 1. Load destination pixel
                        t1 = mem64[stack + frame.dst_ptr]
                        cur_px:32 = mem32[t1]

                        // 2. Fill with outer_cov = (out_h * 255 + 8) >> 4
                        t0 = mem64[stack + frame.out_h]
                        a2 := t0
                        a2 <<= 8
                        a2 -= t0
                        a2 += 8
                        a2 >>= 4
                        a0 := cur_px
                        a1 = mem64[stack + frame.row_fill]
                        invoke color.blend_linear_over
                        cur_px := res

                        // 3. Optional 1px inner top highlight on ry == 1 with inner_cov
                        t0 = mem64[stack + frame.ry]
                        if t0 == 1 then
                            a1 = mem64[stack + frame.hi_c]
                            if a1 ~= 0 then
                                t0 = mem64[stack + frame.in_h]
                                if t0 ~= 0 then
                                    a2 := t0
                                    a2 <<= 8
                                    a2 -= t0
                                    a2 += 8
                                    a2 >>= 4
                                    a0 := cur_px
                                    invoke color.blend_linear_over
                                    cur_px := res
                                end
                            end
                        end

                        // 4. Optional 1px outer border with border_hits = out_h - in_h
                        a1 = mem64[stack + frame.border_c]
                        if a1 ~= 0 then
                            t0 = mem64[stack + frame.out_h]
                            t1 = mem64[stack + frame.in_h]
                            if t0 >u t1 then
                                t0 -= t1
                                a2 := t0
                                a2 <<= 8
                                a2 -= t0
                                a2 += 8
                                a2 >>= 4
                                a0 := cur_px
                                invoke color.blend_linear_over
                                cur_px := res
                            end
                        end

                        t1 = mem64[stack + frame.dst_ptr]
                        mem32[t1] = cur_px:32
                    end

                .next_px:
                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    px += 1
                end

                t1 = mem64[stack + frame.py]
                t1 += 1
                mem64[stack + frame.py] = t1
                t0 = mem64[stack + frame.y1]
            end
        .ret:
        end
        ret
    end

// draw_rounded_box(surf: *BlitSurface, spec: *RoundedBoxSpec)
draw_rounded_box:
    do
        let decor @ abi.arg2
        decor = 0
        tail_invoke _draw_box_impl
    end

// draw_bordered_box(surf: *BlitSurface, spec: *RoundedBoxSpec)
draw_bordered_box:
    do
        let decor @ abi.arg2
        decor = 1
        tail_invoke _draw_box_impl
    end

// draw_line_segment(surf: *BlitSurface, x0_q4: i32, y0_q4: i32, x1_q4: i32, y1_q4: i32, thickness_q4: i32, argb: u32)
// 16x (4x4) subpixel-AA capsule line segment in Q5 coordinates (1 px = 32 units).
draw_line_segment:
    do
        let surf_in @ abi.arg0, x0_in @ abi.arg1, y0_in @ abi.arg2
        let x1_in @ abi.arg3, y1_in @ abi.arg4, th_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Read 7th ABI argument (argb: u32) BEFORE frame modifies stack pointer
        if_arch aarch64
            mov @t0:32, w6
        elseif_arch x86
            mov @t0:32, dword [rsp + 8]
        end

        if surf_in == 0 then
            ret
        end

        // Sign-extend i32 args
        th_in <<= 32
        th_in >>>= 32
        if th_in <=s 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, stride: u64, ax5: u64, ay5: u64, bx5: u64, by5: u64, dx: u64, dy: u64, len2: u64, r2: u64, r2_len2: u64, col: u64, min_x: u64, max_x: u64, min_y: u64, max_y: u64, py: u64, px: u64, dst_ptr: u64, sx: u64, sy: u64, hits: u64), align 16
            let apx @ abi.s0, apy @ abi.s1, dx_r @ abi.s2, dy_r @ abi.s3, len2_r @ abi.s4, r2_r @ abi.s5

            mem64[stack + frame.col] = t0
            t1 = mem64[surf_in + blit.BlitSurface.pixels]
            if t1 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t1
            t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.stride] = t1

            // Sign-extend Q4 endpoints to i64 and convert to Q5 (* 2) so radius r5 == thickness_q4 exactly
            x0_in <<= 32
            x0_in >>>= 32
            y0_in <<= 32
            y0_in >>>= 32
            x1_in <<= 32
            x1_in >>>= 32
            y1_in <<= 32
            y1_in >>>= 32

            t0 := x0_in
            t0 <<= 1
            mem64[stack + frame.ax5] = t0
            t0 := y0_in
            t0 <<= 1
            mem64[stack + frame.ay5] = t0
            t0 := x1_in
            t0 <<= 1
            mem64[stack + frame.bx5] = t0
            t0 := y1_in
            t0 <<= 1
            mem64[stack + frame.by5] = t0

            dx_r := x1_in
            dx_r -= x0_in
            dx_r <<= 1
            mem64[stack + frame.dx] = dx_r

            dy_r := y1_in
            dy_r -= y0_in
            dy_r <<= 1
            mem64[stack + frame.dy] = dy_r

            t0 := dx_r
            t0 *= t0
            t1 := dy_r
            t1 *= t1
            len2_r := t0
            len2_r += t1
            mem64[stack + frame.len2] = len2_r

            r2_r := th_in
            r2_r *= th_in
            mem64[stack + frame.r2] = r2_r

            t0 := r2_r
            t0 *= len2_r
            mem64[stack + frame.r2_len2] = t0

            // Compute conservative clipped pixel bounding box from Q5 endpoints +/- th_in
            // min_x = (min(ax5, bx5) - th_in) >>> 5
            t0 = mem64[stack + frame.ax5]
            t1 = mem64[stack + frame.bx5]
            if t1 <s t0 then
                t0 := t1
            end
            t0 -= th_in
            t0 >>>= 5
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.min_x] = t0

            // max_x = ((max(ax5, bx5) + th_in + 31) >>> 5) + 1
            t0 = mem64[stack + frame.ax5]
            t1 = mem64[stack + frame.bx5]
            if t1 >s t0 then
                t0 := t1
            end
            t0 += th_in
            t0 += 31
            t0 >>>= 5
            t0 += 1
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            a2:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 >s a2 then
                t1 := a2
            end
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.max_x] = t0
            t1 = mem64[stack + frame.min_x]
            if t1 >=s t0 then
                goto .ret
            end

            // min_y = (min(ay5, by5) - th_in) >>> 5
            t0 = mem64[stack + frame.ay5]
            t1 = mem64[stack + frame.by5]
            if t1 <s t0 then
                t0 := t1
            end
            t0 -= th_in
            t0 >>>= 5
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.min_y] = t0

            // max_y = ((max(ay5, by5) + th_in + 31) >>> 5) + 1
            t0 = mem64[stack + frame.ay5]
            t1 = mem64[stack + frame.by5]
            if t1 >s t0 then
                t0 := t1
            end
            t0 += th_in
            t0 += 31
            t0 >>>= 5
            t0 += 1
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            a2:32 = mem32[surf_in + blit.BlitSurface.height]
            if t1 >s a2 then
                t1 := a2
            end
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.max_y] = t0
            t1 = mem64[stack + frame.min_y]
            if t1 >=s t0 then
                goto .ret
            end

            // Rasterize pixels in [min_x, max_x) x [min_y, max_y)
            mem64[stack + frame.py] = t1
            while t1 <s t0 do
                // dst_ptr = pixels + (py * stride + min_x) * 4
                t0 = mem64[stack + frame.stride]
                t0 *= t1
                a0 = mem64[stack + frame.min_x]
                t0 += a0
                t0 <<= 2
                t1 = mem64[stack + frame.pixels]
                t1 += t0
                mem64[stack + frame.dst_ptr] = t1

                mem64[stack + frame.px] = a0
                a1 = mem64[stack + frame.max_x]
                while a0 <s a1 do
                    t0 = 0
                    mem64[stack + frame.hits] = t0
                    mem64[stack + frame.sy] = t0
                    while t0 <u 4 do
                        // apy = (32*py + 8*sy + 4) - ay5
                        apy = mem64[stack + frame.py]
                        apy <<= 5
                        t1 := t0
                        t1 <<= 3
                        apy += t1
                        apy += 4
                        t1 = mem64[stack + frame.ay5]
                        apy -= t1

                        t0 = 0
                        mem64[stack + frame.sx] = t0
                        while t0 <u 4 do
                            // apx = (32*px + 8*sx + 4) - ax5
                            apx = mem64[stack + frame.px]
                            apx <<= 5
                            t1 := t0
                            t1 <<= 3
                            apx += t1
                            apx += 4
                            t1 = mem64[stack + frame.ax5]
                            apx -= t1

                            if len2_r == 0 then
                                t0 := apx
                                t0 *= t0
                                t1 := apy
                                t1 *= t1
                                t0 += t1
                                if t0 <=u r2_r then
                                    t1 = mem64[stack + frame.hits]
                                    t1 += 1
                                    mem64[stack + frame.hits] = t1
                                end
                            else
                                // dot = apx * dx + apy * dy
                                t0 := apx
                                t0 *= dx_r
                                t1 := apy
                                t1 *= dy_r
                                t0 += t1
                                if t0 <=s 0 then
                                    // Closest to endpoint A
                                    t0 := apx
                                    t0 *= t0
                                    t1 := apy
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u r2_r then
                                        t1 = mem64[stack + frame.hits]
                                        t1 += 1
                                        mem64[stack + frame.hits] = t1
                                    end
                                elseif t0 >=s len2_r then
                                    // Closest to endpoint B: bp = ap - ab
                                    t0 := apx
                                    t0 -= dx_r
                                    t0 *= t0
                                    t1 := apy
                                    t1 -= dy_r
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u r2_r then
                                        t1 = mem64[stack + frame.hits]
                                        t1 += 1
                                        mem64[stack + frame.hits] = t1
                                    end
                                else
                                    // Perpendicular distance: cross^2 <= r2 * len2
                                    t0 := apx
                                    t0 *= dy_r
                                    t1 := apy
                                    t1 *= dx_r
                                    t0 -= t1
                                    t0 *= t0
                                    t1 = mem64[stack + frame.r2_len2]
                                    if t0 <=u t1 then
                                        t1 = mem64[stack + frame.hits]
                                        t1 += 1
                                        mem64[stack + frame.hits] = t1
                                    end
                                end
                            end

                            t0 = mem64[stack + frame.sx]
                            t0 += 1
                            mem64[stack + frame.sx] = t0
                        end

                        t0 = mem64[stack + frame.sy]
                        t0 += 1
                        mem64[stack + frame.sy] = t0
                    end

                    t0 = mem64[stack + frame.hits]
                    if t0 ~= 0 then
                        // cov = (hits * 255 + 8) >> 4
                        a2 := t0
                        a2 <<= 8
                        a2 -= t0
                        a2 += 8
                        a2 >>= 4
                        t1 = mem64[stack + frame.dst_ptr]
                        a0:32 = mem32[t1]
                        a1 = mem64[stack + frame.col]
                        invoke color.blend_linear_over
                        t1 = mem64[stack + frame.dst_ptr]
                        mem32[t1] = res:32
                    end

                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    a0 = mem64[stack + frame.px]
                    a0 += 1
                    mem64[stack + frame.px] = a0
                    a1 = mem64[stack + frame.max_x]
                end

                t1 = mem64[stack + frame.py]
                t1 += 1
                mem64[stack + frame.py] = t1
                t0 = mem64[stack + frame.max_y]
            end
        .ret:
        end
        ret
    end

// blit_retina(surf: *BlitSurface, spec: *RetinaBlitSpec)
// Destination-anchored Retina/CSD blitter delegating 1:1 and unrounded scaled paths to std/gfx/blit.asm,
// and handling arbitrary Q16.16 scaling + premul/opaque + optional 16x AA rounded corner clipping.
blit_retina:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(src_surf: u8[40], op_buf: u8[32], surf: u64, dst_pix: u64, dst_str: u64, src_pix: u64, src_w: u64, src_h: u64, src_str: u64, dx: u64, dy: u64, dw: u64, dh: u64, rad: u64, flags: u64, x0: u64, y0: u64, x1: u64, y1: u64, py: u64, px: u64, dst_ptr: u64, sy_q16: u64, sx_q16: u64, step_x: u64, step_y: u64, u_max: u64, v_max: u64, sample: u64), align 16
            let c00 @ abi.s0, c10 @ abi.s1, c01 @ abi.s2, c11 @ abi.s3, fx @ abi.s4, fy @ abi.s5

            mem64[stack + frame.surf] = surf_in
            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.dst_pix] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.dst_str] = t0

            // Load & validate RetinaBlitSpec
            t0 = mem64[spec_in + RetinaBlitSpec.src_pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_pix] = t0

            t0:32 = mem32[spec_in + RetinaBlitSpec.src_width]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_w] = t0

            t1:32 = mem32[spec_in + RetinaBlitSpec.src_height]
            if t1 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_h] = t1

            a4:32 = mem32[spec_in + RetinaBlitSpec.src_stride_px]
            if a4 <u t0 then
                goto .ret
            end
            mem64[stack + frame.src_str] = a4

            t0:32 = mem32[spec_in + RetinaBlitSpec.dst_x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.dx] = t0

            t0:32 = mem32[spec_in + RetinaBlitSpec.dst_y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.dy] = t0

            t0:32 = mem32[spec_in + RetinaBlitSpec.dst_width]
            t0 <<= 32
            t0 >>>= 32
            if t0 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.dw] = t0

            t1:32 = mem32[spec_in + RetinaBlitSpec.dst_height]
            t1 <<= 32
            t1 >>>= 32
            if t1 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.dh] = t1

            a2:32 = mem32[spec_in + RetinaBlitSpec.corner_radius]
            a2 <<= 32
            a2 >>>= 32
            if a2 <s 0 then
                a2 = 0
            end
            // Clamp corner_radius <= min(dw, dh) / 2
            a3 := t0
            if t1 <s a3 then
                a3 := t1
            end
            a3 >>= 1
            if a2 >s a3 then
                a2 := a3
            end
            mem64[stack + frame.rad] = a2

            t0:32 = mem32[spec_in + RetinaBlitSpec.flags]
            mem64[stack + frame.flags] = t0

            // Initialize stack-local BlitSurface for source so we can delegate to std/gfx/blit.asm
            addr_stack @a0, frame.src_surf
            a1 = mem64[stack + frame.src_pix]
            a2 = mem64[stack + frame.src_w]
            a3 = mem64[stack + frame.src_h]
            a4 = mem64[stack + frame.src_str]
            invoke blit.blit_surface_init
            if res ~= 0 then
                goto .ret
            end

            // Check 1:1 fast delegation paths (zero duplication of std/gfx/blit.asm!)
            t0 = mem64[stack + frame.src_w]
            t1 = mem64[stack + frame.dw]
            if t0 == t1 then
                t0 = mem64[stack + frame.src_h]
                t1 = mem64[stack + frame.dh]
                if t0 == t1 then
                    addr_stack @a2, frame.op_buf
                    t0 = 0
                    mem32[a2 + blit.BlitCopyOp.sx] = t0:32
                    mem32[a2 + blit.BlitCopyOp.sy] = t0:32
                    t0 = mem64[stack + frame.dx]
                    mem32[a2 + blit.BlitCopyOp.dx] = t0:32
                    t0 = mem64[stack + frame.dy]
                    mem32[a2 + blit.BlitCopyOp.dy] = t0:32
                    t0 = mem64[stack + frame.dw]
                    mem32[a2 + blit.BlitCopyOp.w] = t0:32
                    t0 = mem64[stack + frame.dh]
                    mem32[a2 + blit.BlitCopyOp.h] = t0:32

                    t0 = mem64[stack + frame.rad]
                    t1 = mem64[stack + frame.flags]
                    t1 &= BLIT_FLAG_PREMUL
                    if t0 == 0 then
                        a0 = mem64[stack + frame.surf]
                        addr_stack @a1, frame.src_surf
                        if t1 ~= 0 then
                            invoke blit.blit_copy_premul
                        else
                            invoke blit.blit_copy_opaque
                        end
                    else
                        mem32[a2 + blit.BlitRoundOp.radius_px] = t0:32
                        if t1 ~= 0 then
                            t0 = blit.BLIT_MODE_PREMUL
                        else
                            t0 = blit.BLIT_MODE_OPAQUE
                        end
                        mem32[a2 + blit.BlitRoundOp.mode] = t0:32
                        a0 = mem64[stack + frame.surf]
                        addr_stack @a1, frame.src_surf
                        invoke blit.blit_rounded_clip
                    end
                    goto .ret
                end
            end

            // Check unrounded scaled fast delegation paths to std/gfx/blit.asm
            t0 = mem64[stack + frame.rad]
            if t0 == 0 then
                t0 = mem64[stack + frame.flags]
                t1 := t0
                t1 &= BLIT_FLAG_BILINEAR
                a3 := t0
                a3 &= BLIT_FLAG_PREMUL
                if t1 == 0 then
                    if a3 == 0 then
                        // Nearest + opaque -> delegate to blit_scaled_nearest
                        addr_stack @a2, frame.op_buf
                        t0 = 0
                        mem32[a2 + blit.BlitScaleOp.sx] = t0:32
                        mem32[a2 + blit.BlitScaleOp.sy] = t0:32
                        t0 = mem64[stack + frame.src_w]
                        mem32[a2 + blit.BlitScaleOp.sw] = t0:32
                        t0 = mem64[stack + frame.src_h]
                        mem32[a2 + blit.BlitScaleOp.sh] = t0:32
                        t0 = mem64[stack + frame.dx]
                        mem32[a2 + blit.BlitScaleOp.dx] = t0:32
                        t0 = mem64[stack + frame.dy]
                        mem32[a2 + blit.BlitScaleOp.dy] = t0:32
                        t0 = mem64[stack + frame.dw]
                        mem32[a2 + blit.BlitScaleOp.dw] = t0:32
                        t0 = mem64[stack + frame.dh]
                        mem32[a2 + blit.BlitScaleOp.dh] = t0:32
                        a0 = mem64[stack + frame.surf]
                        addr_stack @a1, frame.src_surf
                        invoke blit.blit_scaled_nearest
                        goto .ret
                    end
                else
                    if a3 ~= 0 then
                        // Bilinear + premul -> delegate to blit_scaled_bilinear_premul
                        addr_stack @a2, frame.op_buf
                        t0 = 0
                        mem32[a2 + blit.BlitScaleOp.sx] = t0:32
                        mem32[a2 + blit.BlitScaleOp.sy] = t0:32
                        t0 = mem64[stack + frame.src_w]
                        mem32[a2 + blit.BlitScaleOp.sw] = t0:32
                        t0 = mem64[stack + frame.src_h]
                        mem32[a2 + blit.BlitScaleOp.sh] = t0:32
                        t0 = mem64[stack + frame.dx]
                        mem32[a2 + blit.BlitScaleOp.dx] = t0:32
                        t0 = mem64[stack + frame.dy]
                        mem32[a2 + blit.BlitScaleOp.dy] = t0:32
                        t0 = mem64[stack + frame.dw]
                        mem32[a2 + blit.BlitScaleOp.dw] = t0:32
                        t0 = mem64[stack + frame.dh]
                        mem32[a2 + blit.BlitScaleOp.dh] = t0:32
                        a0 = mem64[stack + frame.surf]
                        addr_stack @a1, frame.src_surf
                        invoke blit.blit_scaled_bilinear_premul
                        goto .ret
                    end
                end
            end

            // General Q16.16 destination-anchored scaled path (supports arbitrary scaling + premul/opaque + bilinear/nearest + AA rounded corners)
            a0 = mem64[stack + frame.surf]
            t0:32 = mem32[a0 + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.dx]
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.x0] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_x1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[a0 + blit.BlitSurface.width]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.dx]
            a1 = mem64[stack + frame.dw]
            t1 += a1
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.x1] = t0
            t1 = mem64[stack + frame.x0]
            if t1 >=s t0 then
                goto .ret
            end

            t0:32 = mem32[a0 + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.dy]
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.y0] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_y1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[a0 + blit.BlitSurface.height]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.dy]
            a1 = mem64[stack + frame.dh]
            t1 += a1
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.y1] = t0
            t1 = mem64[stack + frame.y0]
            if t1 >=s t0 then
                goto .ret
            end

            // step_x = (src_w << 16) / dw, step_y = (src_h << 16) / dh
            a0 = mem64[stack + frame.src_w]
            a0 <<= 16
            a1 = mem64[stack + frame.dw]
            invoke math.divide_unsigned_64
            mem64[stack + frame.step_x] = res

            a0 = mem64[stack + frame.src_h]
            a0 <<= 16
            a1 = mem64[stack + frame.dh]
            invoke math.divide_unsigned_64
            mem64[stack + frame.step_y] = res

            t0 = mem64[stack + frame.src_w]
            t0 -= 1
            t0 <<= 16
            mem64[stack + frame.u_max] = t0

            t0 = mem64[stack + frame.src_h]
            t0 -= 1
            t0 <<= 16
            mem64[stack + frame.v_max] = t0

            // Scanline loop
            t1 = mem64[stack + frame.y0]
            mem64[stack + frame.py] = t1
            t0 = mem64[stack + frame.y1]
            while t1 <s t0 do
                // Compute destination row start pointer
                t0 = mem64[stack + frame.dst_str]
                t0 *= t1
                a0 = mem64[stack + frame.x0]
                t0 += a0
                t0 <<= 2
                a1 = mem64[stack + frame.dst_pix]
                a1 += t0
                mem64[stack + frame.dst_ptr] = a1

                // v_q16 = (py - dy) * step_y + (step_y >> 1) - 32768 (pixel-center mapped)
                t0 = mem64[stack + frame.dy]
                t1 -= t0
                a2 = mem64[stack + frame.step_y]
                t1 *= a2
                a2 >>= 1
                t1 += a2
                mem64[stack + frame.sy_q16] = t1

                mem64[stack + frame.px] = a0
                a1 = mem64[stack + frame.x1]
                while a0 <s a1 do
                    // Optional rounded corner coverage (0..255)
                    a3 = 255
                    t0 = mem64[stack + frame.rad]
                    if t0 >s 0 then
                        // Local box coordinates rx = px - dx, ry = py - dy
                        t1 = mem64[stack + frame.dx]
                        a0 -= t1        // rx
                        t1 = mem64[stack + frame.py]
                        a2 = mem64[stack + frame.dy]
                        t1 -= a2        // ry

                        // Check if in corner
                        a4 = 0
                        if t1 <s t0 then
                            a4 = 1
                            a1 := t1    // ly
                        else
                            a2 = mem64[stack + frame.dh]
                            a2 -= t0
                            if t1 >=s a2 then
                                a4 = 1
                                a1 = mem64[stack + frame.dh]
                                a1 -= 1
                                a1 -= t1
                            end
                        end
                        if a4 ~= 0 then
                            a4 = 0
                            if a0 <s t0 then
                                a4 = 1
                                // lx already in a0
                            else
                                a2 = mem64[stack + frame.dw]
                                a2 -= t0
                                if a0 >=s a2 then
                                    a4 = 1
                                    a2 = mem64[stack + frame.dw]
                                    a2 -= 1
                                    a2 -= a0
                                    a0 := a2
                                end
                            end
                            if a4 ~= 0 then
                                a2 := t0
                                a3 = 0
                                invoke _corner_hits16
                                if res == 0 then
                                    goto .next_x
                                end
                                a3 := res
                                a3 <<= 8
                                a3 -= res
                                a3 += 8
                                a3 >>= 4
                            else
                                a3 = 255
                            end
                        end
                    end

                    // Save corner coverage in fx temporarily? Better: sample source pixel first (preserve cov in c11? No, stack!)
                    // Actually compute u_q16 = (px - dx) * step_x + (step_x >> 1)
                    mem64[stack + frame.sample] = a3        // temporarily hold cov in sample slot!
                    t0 = mem64[stack + frame.px]
                    t1 = mem64[stack + frame.dx]
                    t0 -= t1
                    a2 = mem64[stack + frame.step_x]
                    t0 *= a2
                    a2 >>= 1
                    t0 += a2
                    mem64[stack + frame.sx_q16] = t0

                    t1 = mem64[stack + frame.flags]
                    t1 &= BLIT_FLAG_BILINEAR
                    if t1 == 0 then
                        // Nearest sample: sx = clamp(u_q16 >> 16, 0, src_w - 1)
                        t0 >>= 16
                        a0 = mem64[stack + frame.src_w]
                        a0 -= 1
                        if t0 >u a0 then
                            t0 := a0
                        end
                        t1 = mem64[stack + frame.sy_q16]
                        t1 >>= 16
                        a1 = mem64[stack + frame.src_h]
                        a1 -= 1
                        if t1 >u a1 then
                            t1 := a1
                        end
                        a2 = mem64[stack + frame.src_str]
                        t1 *= a2
                        t1 += t0
                        t1 <<= 2
                        a2 = mem64[stack + frame.src_pix]
                        a2 += t1
                        c00:32 = mem32[a2]
                    else
                        // Bilinear sample centered at (u_q16 - 32768, v_q16 - 32768)
                        movi @a0, 32768
                        if t0 <=u a0 then
                            t0 = 0
                        else
                            t0 -= a0
                        end
                        a1 = mem64[stack + frame.u_max]
                        if t0 >u a1 then
                            t0 := a1
                        end
                        fx := t0
                        fx >>= 8
                        fx &= 0xFF
                        a2 := t0
                        a2 >>= 16           // sx0
                        a3 := a2
                        a3 += 1
                        t1 = mem64[stack + frame.src_w]
                        t1 -= 1
                        if a3 >u t1 then
                            a3 := t1        // sx1
                        end

                        t0 = mem64[stack + frame.sy_q16]
                        if t0 <=u a0 then
                            t0 = 0
                        else
                            t0 -= a0
                        end
                        a1 = mem64[stack + frame.v_max]
                        if t0 >u a1 then
                            t0 := a1
                        end
                        fy := t0
                        fy >>= 8
                        fy &= 0xFF
                        t0 >>= 16           // sy0
                        t1 := t0
                        t1 += 1
                        a0 = mem64[stack + frame.src_h]
                        a0 -= 1
                        if t1 >u a0 then
                            t1 := a0        // sy1
                        end

                        // Fetch 4 neighbors c00, c10, c01, c11
                        a0 = mem64[stack + frame.src_str]
                        t0 *= a0
                        t1 *= a0
                        a1 = mem64[stack + frame.src_pix]

                        a4 := t0
                        a4 += a2
                        a4 <<= 2
                        a4 += a1
                        c00:32 = mem32[a4]

                        a4 := t0
                        a4 += a3
                        a4 <<= 2
                        a4 += a1
                        c10:32 = mem32[a4]

                        a4 := t1
                        a4 += a2
                        a4 <<= 2
                        a4 += a1
                        c01:32 = mem32[a4]

                        a4 := t1
                        a4 += a3
                        a4 <<= 2
                        a4 += a1
                        c11:32 = mem32[a4]

                        // Bilinear blend all 4 channels with weights (256-fx)*(256-fy) etc.
                        a4 = 0              // final argb
                        t0 = 0              // shift = 0, 8, 16, 24
                        while t0 <=u 24 do
                            // Extract channel from c00, c10, c01, c11
                            a0 := c00
                            a1 := c10
                            a2 := c01
                            a3 := c11
                            if t0 == 8 then
                                a0 >>= 8
                                a1 >>= 8
                                a2 >>= 8
                                a3 >>= 8
                            elseif t0 == 16 then
                                a0 >>= 16
                                a1 >>= 16
                                a2 >>= 16
                                a3 >>= 16
                            elseif t0 == 24 then
                                a0 >>= 24
                                a1 >>= 24
                                a2 >>= 24
                                a3 >>= 24
                            end
                            a0 &= 0xFF
                            a1 &= 0xFF
                            a2 &= 0xFF
                            a3 &= 0xFF

                            // top = a0 * (256 - fx) + a1 * fx
                            t1 = 256
                            t1 -= fx
                            a0 *= t1
                            a1 *= fx
                            a0 += a1

                            // bot = a2 * (256 - fx) + a3 * fx
                            a2 *= t1
                            a3 *= fx
                            a2 += a3

                            // val = (top * (256 - fy) + bot * fy + 32768) >> 16
                            t1 = 256
                            t1 -= fy
                            a0 *= t1
                            a2 *= fy
                            a0 += a2
                            movi @t1, 32768
                            a0 += t1
                            a0 >>= 16
                            if a0 >u 255 then
                                a0 = 255
                            end

                            if t0 == 8 then
                                a0 <<= 8
                            elseif t0 == 16 then
                                a0 <<= 16
                            elseif t0 == 24 then
                                a0 <<= 24
                            end
                            a4 |= a0
                            t0 += 8
                        end
                        c00 := a4
                    end

                    // Composite c00 onto destination with saved corner coverage
                    a2 = mem64[stack + frame.sample]    // corner cov (1..255)
                    t0 = mem64[stack + frame.flags]
                    t0 &= BLIT_FLAG_PREMUL
                    if t0 == 0 then
                        // Force opaque alpha on source
                        movi @t1, 0xFF000000
                        c00 |= t1
                        if a2 == 255 then
                            t1 = mem64[stack + frame.dst_ptr]
                            mem32[t1] = c00:32
                        else
                            t1 = mem64[stack + frame.dst_ptr]
                            a0:32 = mem32[t1]
                            a1 := c00
                            invoke color.blend_linear_over
                            t1 = mem64[stack + frame.dst_ptr]
                            mem32[t1] = res:32
                        end
                    else
                        // Premultiplied source: scale all 4 lanes by corner cov, then blit.blend_over
                        if a2 <u 255 then
                            // Scale c00's 4 channels by a2 (/255)
                            a0 := c00
                            a1 := a2
                            // Inline mul255 across 4 bytes cleanly via blit.mul255
                            c10 = 0
                            t0 = 0
                            while t0 <=u 24 do
                                a0 := c00
                                if t0 == 8 then
                                    a0 >>= 8
                                elseif t0 == 16 then
                                    a0 >>= 16
                                elseif t0 == 24 then
                                    a0 >>= 24
                                end
                                a0 &= 0xFF
                                a0 *= a2
                                a0 += 128
                                t1 := a0
                                t1 >>= 8
                                a0 += t1
                                a0 >>= 8
                                if t0 == 8 then
                                    a0 <<= 8
                                elseif t0 == 16 then
                                    a0 <<= 16
                                elseif t0 == 24 then
                                    a0 <<= 24
                                end
                                c10 |= a0
                                t0 += 8
                            end
                            c00 := c10
                        end
                        t1 = mem64[stack + frame.dst_ptr]
                        a0:32 = mem32[t1]
                        a1 := c00
                        invoke blit.blend_over
                        t1 = mem64[stack + frame.dst_ptr]
                        mem32[t1] = res:32
                    end

                .next_x:
                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    a0 = mem64[stack + frame.px]
                    a0 += 1
                    mem64[stack + frame.px] = a0
                    a1 = mem64[stack + frame.x1]
                end

                t1 = mem64[stack + frame.py]
                t1 += 1
                mem64[stack + frame.py] = t1
                t0 = mem64[stack + frame.y1]
            end
        .ret:
        end
        ret
    end

end
