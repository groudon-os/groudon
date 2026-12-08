// user/lib/gfx/vector_rast.asm — GVEC v1 Geometry, Stroke Expansion & Analytic Linear-Light Rasterizer
// Dependencies: std/gfx/blit.asm, user/lib/gfx/math.asm, user/lib/gfx/color.asm, user/lib/gfx/blur_shadow.asm
// Pure dual-arch (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`), 0 bytes emitted on import.
// Regions: rodata, text

import "std/gfx/blit.asm" as blit
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/blur_shadow.asm" as effects

if_arch x86
    bits 64
end

// ============================================================================
// Public Constants & Error Codes
// ============================================================================

ERR_OK            = 0
ERR_SYNTAX        = 1
ERR_UNSUPPORTED   = 2
ERR_RANGE         = 3
ERR_LIMIT         = 4
ERR_UNBALANCED    = 5
ERR_INVALID_REF   = 6
ERR_NOT_FOUND     = 7
ERR_OUT_OF_MEMORY = 8
ERR_BAD_ARG       = 9

RENDER_STRETCH    = 1
RENDER_DEFLATE    = 2

PACK_KIND_RAW     = 1
PACK_KIND_DEFLATE = 3
PACK_FLAG_SYMBOLIC = 1
PACK_FLAG_COLOR    = 2

// Spec 13 §11 Baseline Resource Limits
MAX_SOURCE_BYTES   = 16777216           // 16 MiB
MAX_LINE_BYTES     = 1048576            // 1 MiB
MAX_CANVAS_Q16     = 4294967296         // 65536 << 16
MAX_COORD_Q16      = 68719476736        // 1048576 << 16
MAX_CTM_LINEAR_Q16 = 268435456          // 4096 << 16
MAX_TARGET_DIM     = 8192
MAX_TARGET_PIXELS  = 16777216
MAX_NESTING        = 32
MAX_DEFS           = 4096
MAX_STOPS          = 256
MAX_DASHES         = 32
MAX_COMMANDS       = 1000000
MAX_PATH_SEGMENTS  = 2000000
MAX_BLUR_RADIUS    = 128
MAX_RASTER_PIXELS  = 16777216

// Paint, Cap, Join, Winding, Blend, Def kinds
PAINT_NONE         = 0
PAINT_SOLID        = 1
PAINT_CURRENT      = 2
PAINT_GRAD         = 3

CAP_BUTT           = 0
CAP_ROUND          = 1
CAP_SQUARE         = 2

JOIN_MITER         = 0
JOIN_ROUND         = 1
JOIN_BEVEL         = 2

WIND_NONZERO       = 0
WIND_EVENODD       = 1

BLEND_SOURCE_OVER  = 0
BLEND_MULTIPLY     = 1
BLEND_SCREEN       = 2

DEF_GRAD           = 1
DEF_BLOCK          = 2
DEF_RASTER         = 3

GRAD_LINEAR        = 0
GRAD_RADIAL        = 1
GRAD_CONIC         = 2
GRAD_FLAG_SRGB     = 128

// ============================================================================
// Public & Internal Structs (layout=c, compile-time assert verified)
// ============================================================================

struct PackEntry, layout=c
    payload_ptr:  u64       // +0
    payload_len:  u32       // +8
    raw_len:      u32       // +12
    kind:         u8        // +16
    flags:        u8        // +17
    nominal_size: u16       // +18
    _pad:         u32       // +20
end
assert PackEntry.SIZE         == 24
assert PackEntry.ALIGN        == 8
assert PackEntry.payload_ptr  == 0
assert PackEntry.payload_len  == 8
assert PackEntry.raw_len      == 12
assert PackEntry.kind         == 16
assert PackEntry.flags        == 17
assert PackEntry.nominal_size == 18

struct Diagnostic, layout=c
    error_code: u32         // +0
    line:       u32         // +4
    column:     u32         // +8
    _pad:       u32         // +12
end
assert Diagnostic.SIZE       == 16
assert Diagnostic.ALIGN      == 4
assert Diagnostic.error_code == 0
assert Diagnostic.line       == 4
assert Diagnostic.column     == 8

struct RenderSpec, layout=c
    src_ptr:     u64        // +0
    src_len:     u64        // +8
    scratch_ptr: u64        // +16
    scratch_len: u64        // +24
    dst_x:       i32        // +32
    dst_y:       i32        // +36
    dst_width:   i32        // +40
    dst_height:  i32        // +44
    tint_argb:   u32        // +48
    flags:       u32        // +52
    out_diag:    u64        // +56
end
assert RenderSpec.SIZE        == 64
assert RenderSpec.ALIGN       == 8
assert RenderSpec.src_ptr     == 0
assert RenderSpec.src_len     == 8
assert RenderSpec.scratch_ptr == 16
assert RenderSpec.scratch_len == 24
assert RenderSpec.dst_x       == 32
assert RenderSpec.dst_y       == 36
assert RenderSpec.dst_width   == 40
assert RenderSpec.dst_height  == 44
assert RenderSpec.tint_argb   == 48
assert RenderSpec.flags       == 52
assert RenderSpec.out_diag    == 56

// 2D affine matrix in Q32.16: x' = a*x + c*y + e, y' = b*x + d*y + f
struct Matrix2D, layout=c
    a: i64                  // +0
    b: i64                  // +8
    c: i64                  // +16
    d: i64                  // +24
    e: i64                  // +32
    f: i64                  // +40
end
assert Matrix2D.SIZE == 48

struct DrawState, layout=c
    ctm:          u8[48]    // +0    Matrix2D (48 B)
    fill_kind:    u32       // +48
    fill_val:     u32       // +52   ARGB8888 or def index
    stroke_kind:  u32       // +56
    stroke_val:   u32       // +60
    width_q16:    i64       // +64
    miter_q16:    i64       // +72
    opacity_q16:  i64       // +80
    blur_r_q16:   i64       // +88
    shadow_dx:    i64       // +96
    shadow_dy:    i64       // +104
    shadow_r:     i64       // +112
    shadow_color: u32       // +120
    shadow_on:    u32       // +124
    cap:          u32       // +128
    join:         u32       // +132
    winding:      u32       // +136
    blend_mode:   u32       // +140
    dash_count:   u32       // +144
    clip_local:   u32       // +148  clips pushed at this push-stack level
    dash_offset:  i64       // +152
    dash_arr:     i64[32]   // +160  32 * 8 = 256 B
end
assert DrawState.SIZE == 416

struct DefEntry, layout=c
    name_off: u32           // +0
    name_len: u16           // +4
    kind:     u8            // +6    DEF_GRAD / DEF_BLOCK / DEF_RASTER
    subkind:  u8            // +7    GRAD_* | GRAD_FLAG_SRGB
    data_off: u64           // +8    stop start idx / body offset / rgba pix ptr
    data_len: u64           // +16   stop count / body len / (h<<32)|w
    p0:       i64           // +24   x1 / cx / start_line
    p1:       i64           // +32   y1 / cy
    p2:       i64           // +40   x2 / r / start_angle
    p3:       i64           // +48   y2
    _pad:     u64           // +56
end
assert DefEntry.SIZE == 64

struct GradStop, layout=c
    offset_q16: i64         // +0
    argb:       u32         // +8
    _pad:       u32         // +12
end
assert GradStop.SIZE == 16

struct VecPoint, layout=c
    x: i64                  // +0    Q32.16
    y: i64                  // +8    Q32.16
end
assert VecPoint.SIZE == 16

struct Contour, layout=c
    start:  u32             // +0
    count:  u32             // +4
    closed: u32             // +8
    _pad:   u32             // +12
end
assert Contour.SIZE == 16

struct Edge, layout=c
    x0: i32                 // +0    Q8 subpixels
    y0: i32                 // +4
    x1: i32                 // +8
    y1: i32                 // +12
end
assert Edge.SIZE == 16

struct ClipEntry, layout=c
    prev_mask:  u64         // +0
    arena_mark: u64         // +8
end
assert ClipEntry.SIZE == 16

struct CubicArgs, layout=c
    c1x: i64                // +0
    c1y: i64                // +8
    c2x: i64                // +16
    c2y: i64                // +24
    ex:  i64                // +32
    ey:  i64                // +40
end
assert CubicArgs.SIZE == 48

struct ArcArgs, layout=c
    rx:      i64            // +0
    ry:      i64            // +8
    rot_deg: i64            // +16
    ex:      i64            // +24
    ey:      i64            // +32
    large:   u32            // +40
    sweep:   u32            // +44
end
assert ArcArgs.SIZE == 48

struct RoundRectArgs, layout=c
    x:           i64        // +0
    y:           i64        // +8
    w:           i64        // +16
    h:           i64        // +24
    r:           i64        // +32
    is_squircle: u64        // +40
end
assert RoundRectArgs.SIZE == 48

struct ImageArgs, layout=c
    def_idx: u64            // +0
    x:       i64            // +8
    y:       i64            // +16
    w:       i64            // +24
    h:       i64            // +32
end
assert ImageArgs.SIZE == 40

struct BBox, layout=c
    x0: i32                 // +0
    y0: i32                 // +4
    w:  u32                 // +8
    h:  u32                 // +12
end
assert BBox.SIZE == 16

struct PaintTarget, layout=c
    pixels:      u64        // +0   target *u32 buffer
    clip_mask:   u64        // +8   optional *u8 clip mask (0 = none)
    width:       u32        // +16  target buffer width
    height:      u32        // +20  target buffer height
    off_x:       i32        // +24  buffer origin X in cur_surface coords
    off_y:       i32        // +28  buffer origin Y in cur_surface coords
    paint_kind:  u32        // +32
    paint_val:   u32        // +36
    opacity_u8:  u32        // +40
    blend_mode:  u32        // +44
end
assert PaintTarget.SIZE == 48

// Central render/validation context (allocated in scratch for render, or stack for validate)
struct RenderCtx, layout=c
    // Source & lexer state (+0..+47)
    src_ptr:       u64      // +0
    src_len:       u64      // +8
    pos:           u64      // +16
    line:          u32      // +24
    col:           u32      // +28
    err_code:      u32      // +32
    err_line:      u32      // +36
    err_col:       u32      // +40
    validate_only: u32      // +44
    // Arena bump allocator (+48..+71)
    arena_base:    u64      // +48
    arena_pos:     u64      // +56
    arena_end:     u64      // +64
    // Canvas & device mapping (+72..+231)
    canvas_w:      i64      // +72   Q32.16
    canvas_h:      i64      // +80   Q32.16
    base_ctm:      u8[48]   // +88   canvas -> stage device Q32.16
    dev_ctm:       u8[48]   // +136  local -> cur_surface device Q32.16
    inv_ctm:       u8[48]   // +184  cur_surface device -> local Q32.16
    // Active target surface (+232..+287)
    cur_pixels:    u64      // +232  *u32 straight sRGB ARGB8888
    cur_clip:      u64      // +240  *u8 coverage mask (0 = unclipped)
    cur_w:         u32      // +248
    cur_h:         u32      // +252
    cur_ox:        i32      // +256  device X origin of cur_pixels in stage space
    cur_oy:        i32      // +260  device Y origin of cur_pixels in stage space
    stage_pixels:  u64      // +264
    stage_w:       u32      // +272
    stage_h:       u32      // +276
    tint_argb:     u32      // +280
    flags:         u32      // +284
    // Tables (+288..+351)
    defs_ptr:      u64      // +288  *DefEntry (or *u64 compact table in validate)
    defs_count:    u32      // +296
    defs_cap:      u32      // +300
    stops_ptr:     u64      // +304  *GradStop
    stops_count:   u32      // +312
    stops_cap:     u32      // +316
    states_ptr:    u64      // +320  *DrawState[MAX_NESTING + 2]
    state_top:     u32      // +328  index of active DrawState
    nesting_depth: u32      // +332  combined push+clip+layer+mask+define depth
    clips_ptr:     u64      // +336  *ClipEntry[MAX_NESTING + 2]
    clip_top:      u32      // +344  total active clips
    _pad0:         u32      // +348
    // Transient shape geometry buffers (+352..+407)
    pts_ptr:       u64      // +352  *VecPoint
    pts_count:     u32      // +360
    pts_cap:       u32      // +364
    ctrs_ptr:      u64      // +368  *Contour
    ctrs_count:    u32      // +376
    ctrs_cap:      u32      // +380
    edges_ptr:     u64      // +384  *Edge
    edges_count:   u32      // +392
    edges_cap:     u32      // +396
    // Spec 13 §11 counters (+400..+431)
    cmd_count:     u64      // +400
    seg_count:     u64      // +408
    raster_pixels: u64      // +416
    tol_local_q16: i64      // +424  local flattening tolerance for current shape
    // Bounding box of current edges in cur_surface pixels (+432..+447)
    edge_min_x:    i32      // +432
    edge_min_y:    i32      // +436
    edge_max_x:    i32      // +440
    edge_max_y:    i32      // +444
end
assert RenderCtx.SIZE == 448

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract set_error
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

contract arena_alloc
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract arena_alloc_zero
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 32
    stack_net 0
end

contract mem_copy
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract state_init_default
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg1, abi.t0, flags
    stack_max 0
    stack_net 0
end

contract mat_identity
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

contract mat_check_valid
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract mat_mul
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 144
    stack_net 0
end

contract mat_apply
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract mat_apply_checked
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract mat_invert
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

contract compute_dev_ctm
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 224
    stack_net 0
end

contract compute_max_sv_q16
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 144
    stack_net 0
end

contract blend_pixel_mode
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract lerp_srgb_premul
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 144
    stack_net 0
end

contract eval_gradient
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract shape_begin
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract contour_begin
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract contour_add_pt
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract contour_close_cur
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract flatten_quad
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 864
    stack_net 0
end

contract flatten_cubic
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1088
    stack_net 0
end

contract flatten_arc
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

contract build_rect
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

contract build_roundrect
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end

contract build_ellipse
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

contract _edge_add_dev
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract _emit_poly_dev
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 832
    stack_net 0
end

contract _emit_round_fan
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1600
    stack_net 0
end

contract _stroke_contour_edges
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 2048
    stack_net 0
end

contract _dash_and_stroke_contour
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 2400
    stack_net 0
end

contract _rast_span_row
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract rasterize_edges_to_mask
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

contract _composite_mask_paint
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

contract _contours_to_fill_edges
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract _contours_to_stroke_edges
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 2560
    stack_net 0
end

contract paint_shape
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 3072
    stack_net 0
end

contract apply_clip_path
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end

contract draw_image_rect
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, align=8
_rast_rodata_anchor:
    qword 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// set_error(ctx: *RenderCtx, err_code: u32)
// Records first error with current line/column.
set_error:
    do
        let ctx @ abi.arg0, code @ abi.arg1
        let t0 @ abi.t0

        t0:32 = mem32[ctx + RenderCtx.err_code]
        if t0 == 0 then
            mem32[ctx + RenderCtx.err_code] = code:32
            t0:32 = mem32[ctx + RenderCtx.line]
            mem32[ctx + RenderCtx.err_line] = t0:32
            t0:32 = mem32[ctx + RenderCtx.col]
            mem32[ctx + RenderCtx.err_col] = t0:32
        end
        ret
    end

// arena_alloc(ctx: *RenderCtx, size: u64) -> ptr (0 on OOM)
arena_alloc:
    do
        let ctx @ abi.arg0, sz @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Align size up to 8 bytes (overflow-safe)
        sz += 7
        if sz <u 7 then
            res = 0
            ret
        end
        sz &= -8

        t0 = mem64[ctx + RenderCtx.arena_pos]
        t1 := t0
        t1 += sz
        if t1 <u t0 then
            res = 0
            ret
        end
        sz = mem64[ctx + RenderCtx.arena_end]
        if t1 >u sz then
            res = 0
            ret
        end
        mem64[ctx + RenderCtx.arena_pos] = t1
        res := t0
        ret
    end

// arena_alloc_zero(ctx: *RenderCtx, size: u64) -> ptr (0 on OOM)
arena_alloc_zero:
    do
        let ctx @ abi.arg0, sz @ abi.arg1, p @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, locals(sz_s: u64), align 16
            mem64[stack + frame.sz_s] = sz
            invoke arena_alloc
            if res ~= 0 then
                p := res
                t1 = mem64[stack + frame.sz_s]
                t0 = 0
                while t1 >=u 8 do
                    mem64[p] = t0
                    p += 8
                    t1 -= 8
                end
                while t1 ~= 0 do
                    mem8[p] = t0
                    p += 1
                    t1 -= 1
                end
            end
        end
        ret
    end

// mem_copy(dst: *u8, src: *const u8, len: u64)
mem_copy:
    do
        let dst @ abi.arg0, src @ abi.arg1, len @ abi.arg2
        let t0 @ abi.t0

        while len >=u 8 do
            t0 = mem64[src]
            mem64[dst] = t0
            src += 8
            dst += 8
            len -= 8
        end
        while len ~= 0 do
            t0 = mem8[src]
            mem8[dst] = t0
            src += 1
            dst += 1
            len -= 1
        end
        ret
    end

// mat_identity(m: *Matrix2D)
mat_identity:
    do
        let m @ abi.arg0
        let t0 @ abi.t0

        movi @t0, math.FIXED_ONE
        mem64[m + Matrix2D.a] = t0
        mem64[m + Matrix2D.d] = t0
        t0 = 0
        mem64[m + Matrix2D.b] = t0
        mem64[m + Matrix2D.c] = t0
        mem64[m + Matrix2D.e] = t0
        mem64[m + Matrix2D.f] = t0
        ret
    end

// state_init_default(st: *DrawState)
// Spec 13 §6 default: black fill, no stroke, width 1, butt, miter, miter 4, solid dash, nonzero, opacity 1, identity CTM, source-over.
state_init_default:
    do
        let st @ abi.arg0, idx @ abi.arg1
        let t0 @ abi.t0

        // Zero entire DrawState (416 B = 52 qwords)
        t0 = 0
        idx = 0
        while idx <u DrawState.SIZE do
            mem64[st + idx] = t0
            idx += 8
        end

        movi @t0, math.FIXED_ONE
        mem64[st + DrawState.ctm + Matrix2D.a] = t0
        mem64[st + DrawState.ctm + Matrix2D.d] = t0
        mem64[st + DrawState.width_q16] = t0
        mem64[st + DrawState.opacity_q16] = t0
        t0 <<= 2                                // 4.0 in Q16
        mem64[st + DrawState.miter_q16] = t0

        t0 = PAINT_SOLID
        mem32[st + DrawState.fill_kind] = t0:32
        movi @t0, 0xFF000000                    // opaque black
        mem32[st + DrawState.fill_val] = t0:32
        ret
    end

// mat_check_valid(m: *const Matrix2D) -> ok: u64 (1 valid, 0 singular or out of range)
mat_check_valid:
    do
        let m @ abi.arg0, lim @ abi.arg1, a @ abi.arg2, b @ abi.arg3, c @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        movi @lim, MAX_CTM_LINEAR_Q16
        a = mem64[m + Matrix2D.a]
        t0 := a
        if t0 <s 0 then
            t0 = -t0
        end
        if t0 >u lim then
            res = 0
            ret
        end

        b = mem64[m + Matrix2D.b]
        t0 := b
        if t0 <s 0 then
            t0 = -t0
        end
        if t0 >u lim then
            res = 0
            ret
        end

        c = mem64[m + Matrix2D.c]
        t0 := c
        if t0 <s 0 then
            t0 = -t0
        end
        if t0 >u lim then
            res = 0
            ret
        end

        t1 = mem64[m + Matrix2D.d]
        t0 := t1
        if t0 <s 0 then
            t0 = -t0
        end
        if t0 >u lim then
            res = 0
            ret
        end

        // Exact Q32.32 determinant: |a|,|b|,|c|,|d| <= 2^28 => |a*d|,|b*c| <= 2^56 (zero overflow in i64!)
        t0 := a
        t0 *= t1
        t1 := b
        t1 *= c
        t0 -= t1
        if t0 == 0 then
            res = 0
            ret
        end

        // Check translation within MAX_COORD_Q16
        movi @lim, MAX_COORD_Q16
        t0 = mem64[m + Matrix2D.e]
        if t0 <s 0 then
            t0 = -t0
        end
        if t0 >u lim then
            res = 0
            ret
        end
        t0 = mem64[m + Matrix2D.f]
        if t0 <s 0 then
            t0 = -t0
        end
        if t0 >u lim then
            res = 0
            ret
        end

        res = 1
        ret
    end

// mat_mul(out: *Matrix2D, m1: *const Matrix2D, m2: *const Matrix2D) -> ok: u64 (1 ok, 0 overflow)
// Computes out = m1 * m2 (safe even if out == m1 or out == m2).
mat_mul:
    do
        let out_in @ abi.arg0, m1_in @ abi.arg1, m2_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(tmp: u8[48]), align 16
            let out @ abi.s0, m1 @ abi.s1, m2 @ abi.s2, acc @ abi.s3
            out := out_in
            m1 := m1_in
            m2 := m2_in

            // a' = a1*a2 + c1*b2
            a0 = mem64[m1 + Matrix2D.a]
            a1 = mem64[m2 + Matrix2D.a]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc := r0
            a0 = mem64[m1 + Matrix2D.c]
            a1 = mem64[m2 + Matrix2D.b]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc += r0
            mem64[stack + frame.tmp + Matrix2D.a] = acc

            // b' = b1*a2 + d1*b2
            a0 = mem64[m1 + Matrix2D.b]
            a1 = mem64[m2 + Matrix2D.a]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc := r0
            a0 = mem64[m1 + Matrix2D.d]
            a1 = mem64[m2 + Matrix2D.b]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc += r0
            mem64[stack + frame.tmp + Matrix2D.b] = acc

            // c' = a1*c2 + c1*d2
            a0 = mem64[m1 + Matrix2D.a]
            a1 = mem64[m2 + Matrix2D.c]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc := r0
            a0 = mem64[m1 + Matrix2D.c]
            a1 = mem64[m2 + Matrix2D.d]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc += r0
            mem64[stack + frame.tmp + Matrix2D.c] = acc

            // d' = b1*c2 + d1*d2
            a0 = mem64[m1 + Matrix2D.b]
            a1 = mem64[m2 + Matrix2D.c]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc := r0
            a0 = mem64[m1 + Matrix2D.d]
            a1 = mem64[m2 + Matrix2D.d]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc += r0
            mem64[stack + frame.tmp + Matrix2D.d] = acc

            // e' = a1*e2 + c1*f2 + e1
            a0 = mem64[m1 + Matrix2D.a]
            a1 = mem64[m2 + Matrix2D.e]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc := r0
            a0 = mem64[m1 + Matrix2D.c]
            a1 = mem64[m2 + Matrix2D.f]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc += r0
            t0 = mem64[m1 + Matrix2D.e]
            acc += t0
            mem64[stack + frame.tmp + Matrix2D.e] = acc

            // f' = b1*e2 + d1*f2 + f1
            a0 = mem64[m1 + Matrix2D.b]
            a1 = mem64[m2 + Matrix2D.e]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc := r0
            a0 = mem64[m1 + Matrix2D.d]
            a1 = mem64[m2 + Matrix2D.f]
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .ovf
            end
            acc += r0
            t0 = mem64[m1 + Matrix2D.f]
            acc += t0
            mem64[stack + frame.tmp + Matrix2D.f] = acc

            // Copy tmp -> out
            t0 = mem64[stack + frame.tmp + 0]
            mem64[out + 0] = t0
            t0 = mem64[stack + frame.tmp + 8]
            mem64[out + 8] = t0
            t0 = mem64[stack + frame.tmp + 16]
            mem64[out + 16] = t0
            t0 = mem64[stack + frame.tmp + 24]
            mem64[out + 24] = t0
            t0 = mem64[stack + frame.tmp + 32]
            mem64[out + 32] = t0
            t0 = mem64[stack + frame.tmp + 40]
            mem64[out + 40] = t0
            r0 = 1
            goto .done
        .ovf:
            r0 = 0
        .done:
        end
        ret
    end

// mat_apply(m: *const Matrix2D, x: i64, y: i64) -> (x': i64, y': i64)
mat_apply:
    do
        let m_in @ abi.arg0, x_in @ abi.arg1, y_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            let m @ abi.s0, x @ abi.s1, y @ abi.s2, ox @ abi.s3, oy @ abi.s4
            m := m_in
            x := x_in
            y := y_in

            a0 = mem64[m + Matrix2D.a]
            a1 := x
            invoke math.fixed_mul_q16
            ox := r0
            a0 = mem64[m + Matrix2D.c]
            a1 := y
            invoke math.fixed_mul_q16
            ox += r0
            t0 = mem64[m + Matrix2D.e]
            ox += t0

            a0 = mem64[m + Matrix2D.b]
            a1 := x
            invoke math.fixed_mul_q16
            oy := r0
            a0 = mem64[m + Matrix2D.d]
            a1 := y
            invoke math.fixed_mul_q16
            oy += r0
            t0 = mem64[m + Matrix2D.f]
            oy += t0

            r0 := ox
            r1 := oy
        end
        ret
    end

// mat_apply_checked(m: *const Matrix2D, x: i64, y: i64, out_pt: *VecPoint) -> ok: u64
// Checks overflow AND transformed coordinate <= MAX_COORD_Q16 (Spec 13 §5, §11).
mat_apply_checked:
    do
        let m_in @ abi.arg0, x_in @ abi.arg1, y_in @ abi.arg2, out_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let m @ abi.s0, x @ abi.s1, y @ abi.s2, out @ abi.s3, ox @ abi.s4, oy @ abi.s5
            m := m_in
            x := x_in
            y := y_in
            out := out_in

            a0 = mem64[m + Matrix2D.a]
            a1 := x
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .bad
            end
            ox := r0
            a0 = mem64[m + Matrix2D.c]
            a1 := y
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .bad
            end
            ox += r0
            t0 = mem64[m + Matrix2D.e]
            ox += t0

            a0 = mem64[m + Matrix2D.b]
            a1 := x
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .bad
            end
            oy := r0
            a0 = mem64[m + Matrix2D.d]
            a1 := y
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .bad
            end
            oy += r0
            t0 = mem64[m + Matrix2D.f]
            oy += t0

            movi @t1, MAX_COORD_Q16
            t0 := ox
            if t0 <s 0 then
                t0 = -t0
            end
            if t0 >u t1 then
                goto .bad
            end
            t0 := oy
            if t0 <s 0 then
                t0 = -t0
            end
            if t0 >u t1 then
                goto .bad
            end

            if out ~= 0 then
                mem64[out + VecPoint.x] = ox
                mem64[out + VecPoint.y] = oy
            end
            r0 = 1
            goto .done
        .bad:
            r0 = 0
        .done:
        end
        ret
    end

// mat_invert(out: *Matrix2D, m: *const Matrix2D) -> ok: u64
// Computes inverse of affine Q32.16 matrix m into out.
mat_invert:
    do
        let out_in @ abi.arg0, m_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ia: i64, ib: i64, ic: i64, id: i64, ie: i64, if_: i64, shift: i64), align 16
            let out @ abi.s0, m @ abi.s1, det @ abi.s2, sc @ abi.s3
            out := out_in
            m := m_in

            // Scale linear terms down if needed so a*d - b*c fits in i64 without overflow
            t0 = 0
            a0 = mem64[m + Matrix2D.a]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end
            a0 = mem64[m + Matrix2D.b]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end
            a0 = mem64[m + Matrix2D.c]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end
            a0 = mem64[m + Matrix2D.d]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end

            sc = 0
            movi @t1, 0x10000000                // 2^28
            while t0 >u t1 do
                t0 >>= 1
                sc += 1
            end
            mem64[stack + frame.shift] = sc

            // Compute det_q16 = ((a>>sc)*(d>>sc) - (b>>sc)*(c>>sc)) in Q16?
            // Actually use fixed_mul_q16 on (a>>sc) etc., keeping full Q16!
            a0 = mem64[m + Matrix2D.a]
            a1 = mem64[m + Matrix2D.d]
            if sc ~= 0 then
                if_arch aarch64
                    asr @a0, @a0, @sc
                    asr @a1, @a1, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @a0, cl
                    sar @a1, cl
                end
            end
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .fail
            end
            det := r0

            a0 = mem64[m + Matrix2D.b]
            a1 = mem64[m + Matrix2D.c]
            if sc ~= 0 then
                if_arch aarch64
                    asr @a0, @a0, @sc
                    asr @a1, @a1, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @a0, cl
                    sar @a1, cl
                end
            end
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .fail
            end
            det -= r0
            if det == 0 then
                goto .fail
            end

            // ia = (d >> sc) / det, ib = -(b >> sc) / det, ic = -(c >> sc) / det, id = (a >> sc) / det
            // Wait: because det was scaled by 2^(-2*sc), dividing (d>>sc) by det gives 2^(+sc) * true_inv,
            // so we shift the result RIGHT by sc!
            a0 = mem64[m + Matrix2D.d]
            if sc ~= 0 then
                if_arch aarch64
                    asr @a0, @a0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @a0, cl
                end
            end
            a1 := det
            invoke math.fixed_div_q16
            if r1 ~= 0 then
                goto .fail
            end
            if sc ~= 0 then
                if_arch aarch64
                    asr @r0, @r0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @r0, cl
                end
            end
            mem64[stack + frame.ia] = r0

            a0 = mem64[m + Matrix2D.b]
            a0 = -a0
            if sc ~= 0 then
                if_arch aarch64
                    asr @a0, @a0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @a0, cl
                end
            end
            a1 := det
            invoke math.fixed_div_q16
            if r1 ~= 0 then
                goto .fail
            end
            if sc ~= 0 then
                if_arch aarch64
                    asr @r0, @r0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @r0, cl
                end
            end
            mem64[stack + frame.ib] = r0

            a0 = mem64[m + Matrix2D.c]
            a0 = -a0
            if sc ~= 0 then
                if_arch aarch64
                    asr @a0, @a0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @a0, cl
                end
            end
            a1 := det
            invoke math.fixed_div_q16
            if r1 ~= 0 then
                goto .fail
            end
            if sc ~= 0 then
                if_arch aarch64
                    asr @r0, @r0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @r0, cl
                end
            end
            mem64[stack + frame.ic] = r0

            a0 = mem64[m + Matrix2D.a]
            if sc ~= 0 then
                if_arch aarch64
                    asr @a0, @a0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @a0, cl
                end
            end
            a1 := det
            invoke math.fixed_div_q16
            if r1 ~= 0 then
                goto .fail
            end
            if sc ~= 0 then
                if_arch aarch64
                    asr @r0, @r0, @sc
                elseif_arch x86_64
                    mov rcx, @sc
                    sar @r0, cl
                end
            end
            mem64[stack + frame.id] = r0

            // ie = -(ia * e + ic * f)
            a0 = mem64[stack + frame.ia]
            a1 = mem64[m + Matrix2D.e]
            invoke math.fixed_mul_q16
            det := r0
            a0 = mem64[stack + frame.ic]
            a1 = mem64[m + Matrix2D.f]
            invoke math.fixed_mul_q16
            det += r0
            det = -det
            mem64[stack + frame.ie] = det

            // if_ = -(ib * e + id * f)
            a0 = mem64[stack + frame.ib]
            a1 = mem64[m + Matrix2D.e]
            invoke math.fixed_mul_q16
            det := r0
            a0 = mem64[stack + frame.id]
            a1 = mem64[m + Matrix2D.f]
            invoke math.fixed_mul_q16
            det += r0
            det = -det
            mem64[stack + frame.if_] = det

            t0 = mem64[stack + frame.ia]
            mem64[out + Matrix2D.a] = t0
            t0 = mem64[stack + frame.ib]
            mem64[out + Matrix2D.b] = t0
            t0 = mem64[stack + frame.ic]
            mem64[out + Matrix2D.c] = t0
            t0 = mem64[stack + frame.id]
            mem64[out + Matrix2D.d] = t0
            t0 = mem64[stack + frame.ie]
            mem64[out + Matrix2D.e] = t0
            t0 = mem64[stack + frame.if_]
            mem64[out + Matrix2D.f] = t0
            r0 = 1
            goto .done
        .fail:
            r0 = 0
        .done:
        end
        ret
    end

// compute_dev_ctm(ctx: *RenderCtx) -> ok: u64
// Computes ctx.dev_ctm = shift(-cur_ox, -cur_oy) * base_ctm * active_state.ctm,
// ctx.inv_ctm = invert(dev_ctm), and ctx.tol_local_q16 for <= 1/16 px device flattening.
compute_dev_ctm:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, align 16
            let ctx @ abi.s0, st @ abi.s1
            ctx := ctx_in

            // Active state pointer = states_ptr + state_top * DrawState.SIZE
            t0:32 = mem32[ctx + RenderCtx.state_top]
            movi @t1, DrawState.SIZE
            t0 *= t1
            st = mem64[ctx + RenderCtx.states_ptr]
            st += t0

            // dev_ctm = base_ctm * st.ctm
            a0 := ctx
            a0 += RenderCtx.dev_ctm
            a1 := ctx
            a1 += RenderCtx.base_ctm
            a2 := st
            invoke mat_mul
            if r0 == 0 then
                goto .done
            end

            // Subtract cur_ox << 16 and cur_oy << 16 from dev_ctm.e, dev_ctm.f
            t0:32 = mem32[ctx + RenderCtx.cur_ox]
            t0 <<= 32
            t0 >>>= 32
            t0 <<= 16
            t1 = mem64[ctx + RenderCtx.dev_ctm + Matrix2D.e]
            t1 -= t0
            mem64[ctx + RenderCtx.dev_ctm + Matrix2D.e] = t1

            t0:32 = mem32[ctx + RenderCtx.cur_oy]
            t0 <<= 32
            t0 >>>= 32
            t0 <<= 16
            t1 = mem64[ctx + RenderCtx.dev_ctm + Matrix2D.f]
            t1 -= t0
            mem64[ctx + RenderCtx.dev_ctm + Matrix2D.f] = t1

            // Compute inv_ctm (if singular due to tiny sub-Q16 dev scale, fallback to identity)
            a0 := ctx
            a0 += RenderCtx.inv_ctm
            a1 := ctx
            a1 += RenderCtx.dev_ctm
            invoke mat_invert
            if r0 == 0 then
                a0 := ctx
                a0 += RenderCtx.inv_ctm
                invoke mat_identity
            end

            // Compute tol_local_q16 = max(1, (4096 << 16) / max(65536, max_sv))
            a0 := ctx
            a0 += RenderCtx.dev_ctm
            invoke compute_max_sv_q16
            movi @t0, math.FIXED_ONE
            if r0 <u t0 then
                r0 := t0
            end
            a1 := r0
            movi @a0, 4096 * 65536              // (1/16 px) << 16
            invoke math.divide_unsigned_64
            if r0 == 0 then
                r0 = 1
            end
            mem64[ctx + RenderCtx.tol_local_q16] = r0
            r0 = 1
        .done:
        end
        ret
    end

// compute_max_sv_q16(m: *const Matrix2D) -> sv_q16: u64
// Exact largest singular value of 2x2 linear matrix [a c; b d] in Q16 (for Spec 13 §9 blur/flattening).
compute_max_sv_q16:
    do
        let m_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(a_v: i64, b_v: i64, c_v: i64, d_v: i64, sc: u64), align 16
            let p @ abi.s0, q @ abi.s1, col1 @ abi.s2, col2 @ abi.s3

            t0 = mem64[m_in + Matrix2D.a]
            mem64[stack + frame.a_v] = t0
            t0 = mem64[m_in + Matrix2D.b]
            mem64[stack + frame.b_v] = t0
            t0 = mem64[m_in + Matrix2D.c]
            mem64[stack + frame.c_v] = t0
            t0 = mem64[m_in + Matrix2D.d]
            mem64[stack + frame.d_v] = t0

            // Find max abs to shift down into <= 2^22 so squares fit cleanly in 64 bits
            t0 = 0
            a0 = mem64[stack + frame.a_v]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end
            a0 = mem64[stack + frame.b_v]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end
            a0 = mem64[stack + frame.c_v]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end
            a0 = mem64[stack + frame.d_v]
            if a0 <s 0 then
                a0 = -a0
            end
            if a0 >u t0 then
                t0 := a0
            end

            p = 0
            movi @t1, 0x400000                  // 2^22
            while t0 >u t1 do
                t0 >>= 1
                p += 1
            end
            mem64[stack + frame.sc] = p

            // Scale down a, b, c, d by sc
            if p ~= 0 then
                t0 = mem64[stack + frame.a_v]
                if_arch aarch64
                    asr @t0, @t0, @p
                elseif_arch x86_64
                    mov rcx, @p
                    sar @t0, cl
                end
                mem64[stack + frame.a_v] = t0
                t0 = mem64[stack + frame.b_v]
                if_arch aarch64
                    asr @t0, @t0, @p
                elseif_arch x86_64
                    mov rcx, @p
                    sar @t0, cl
                end
                mem64[stack + frame.b_v] = t0
                t0 = mem64[stack + frame.c_v]
                if_arch aarch64
                    asr @t0, @t0, @p
                elseif_arch x86_64
                    mov rcx, @p
                    sar @t0, cl
                end
                mem64[stack + frame.c_v] = t0
                t0 = mem64[stack + frame.d_v]
                if_arch aarch64
                    asr @t0, @t0, @p
                elseif_arch x86_64
                    mov rcx, @p
                    sar @t0, cl
                end
                mem64[stack + frame.d_v] = t0
            end

            // col1 = a^2 + b^2, col2 = c^2 + d^2 (each <= 2^45)
            t0 = mem64[stack + frame.a_v]
            col1 := t0
            col1 *= t0
            t0 = mem64[stack + frame.b_v]
            t0 *= t0
            col1 += t0

            t0 = mem64[stack + frame.c_v]
            col2 := t0
            col2 *= t0
            t0 = mem64[stack + frame.d_v]
            t0 *= t0
            col2 += t0

            // p = col1 + col2
            p := col1
            p += col2

            // q = sqrt((col1 - col2)^2 + 4*(a*c + b*d)^2)
            // Shift down by 16 first so squaring fits in 64 bits: d1 = (col1 - col2) >> 16, d2 = 2*(a*c + b*d) >> 16
            t0 := col1
            t0 -= col2
            t0 >>>= 16
            q := t0
            q *= t0

            t0 = mem64[stack + frame.a_v]
            t1 = mem64[stack + frame.c_v]
            t0 *= t1
            a0 = mem64[stack + frame.b_v]
            a1 = mem64[stack + frame.d_v]
            a0 *= a1
            t0 += a0
            t0 >>>= 15                          // *2 >> 16 == >>> 15
            t0 *= t0
            q += t0

            a0 := q
            invoke math.isqrt_64
            r0 <<= 16

            // s2 = (p + r0 + 1) >> 1; sv = isqrt_64(s2) << sc
            t0 := r0
            a0 := p
            a0 += t0
            a0 += 1
            a0 >>= 1
            invoke math.isqrt_64

            p = mem64[stack + frame.sc]
            if p ~= 0 then
                if_arch aarch64
                    lsl @r0, @r0, @p
                elseif_arch x86_64
                    mov rcx, @p
                    shl @r0, cl
                end
            end
        end
        ret
    end

// blend_pixel_mode(dst_argb: u32, src_argb: u32, cov_u8: u32, mode: u32) -> out_argb: u32
// Delegates source-over directly to color.blend_linear_over; implements linear-light multiply & screen.
blend_pixel_mode:
    do
        let dst_in @ abi.arg0, src_in @ abi.arg1, cov_in @ abi.arg2, mode_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        mode_in:32 := mode_in:32
        if mode_in == BLEND_SOURCE_OVER then
            tail_invoke color.blend_linear_over
        end

        // Effective source alpha: sa = mul255(src_a, cov)
        t0 := src_in
        t0 >>= 24
        t0 &= 0xFF
        cov_in:32 := cov_in:32
        if cov_in >u 255 then
            cov_in = 255
        end
        t0 *= cov_in
        t0 += 128
        t1 := t0
        t1 >>= 8
        t0 += t1
        t0 >>= 8
        if t0 == 0 then
            r0:32 := dst_in:32
            ret
        end

        // Check destination alpha == 0 (transparent dst -> same as source-over)
        t1 := dst_in
        t1 >>= 24
        t1 &= 0xFF
        if t1 == 0 then
            t0 <<= 24
            movi @t1, 0x00FFFFFF
            src_in &= t1
            t0 |= src_in
            r0:32 := t0:32
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(dst_v: u64, src_v: u64, mode_v: u64, sa_v: u64, da_v: u64, w_s: u64, w_d: u64, w_b: u64, w_out: u64, half_w: u64, acc: u64), align 16
            let ch_s @ abi.s0, c_src @ abi.s1, c_dst @ abi.s2, bv @ abi.s3, sa_r @ abi.s4, da_r @ abi.s5

            mem64[stack + frame.dst_v] = dst_in
            mem64[stack + frame.src_v] = src_in
            mem64[stack + frame.mode_v] = mode_in
            sa_r := t0
            da_r := t1
            mem64[stack + frame.sa_v] = sa_r
            mem64[stack + frame.da_v] = da_r

            // Weights scaled by 255*255:
            //   w_s = sa * (255 - da), w_d = da * (255 - sa), w_b = sa * da
            //   w_out = w_s + w_d + w_b = 255 * sa + da * (255 - sa)
            t0 = 255
            t0 -= da_r
            t0 *= sa_r
            mem64[stack + frame.w_s] = t0

            t1 = 255
            t1 -= sa_r
            t1 *= da_r
            mem64[stack + frame.w_d] = t1

            a0 := sa_r
            a0 *= da_r
            mem64[stack + frame.w_b] = a0

            t0 += t1
            t0 += a0
            mem64[stack + frame.w_out] = t0
            t1 := t0
            t1 >>= 1
            mem64[stack + frame.half_w] = t1

            // out_a = round(w_out / 255)
            t0 += 128
            t1 := t0
            t1 >>= 8
            t0 += t1
            t0 >>= 8
            if t0 >u 255 then
                t0 = 255
            end
            t0 <<= 24
            mem64[stack + frame.acc] = t0

            ch_s = 16
            while ch_s <=u 16 do
                a0 = mem64[stack + frame.src_v]
                if ch_s == 16 then
                    a0 >>= 16
                elseif ch_s == 8 then
                    a0 >>= 8
                end
                a0 &= 0xFF
                invoke color.to_linear12
                c_src := r0

                a0 = mem64[stack + frame.dst_v]
                if ch_s == 16 then
                    a0 >>= 16
                elseif ch_s == 8 then
                    a0 >>= 8
                end
                a0 &= 0xFF
                invoke color.to_linear12
                c_dst := r0

                // Compute B(c_dst, c_src) in 0..4095
                t0 = mem64[stack + frame.mode_v]
                if t0 == BLEND_MULTIPLY then
                    // (c_dst * c_src + 2048) / 4095
                    a0 := c_dst
                    a0 *= c_src
                    a0 += 2048
                    movi @a1, 4095
                    invoke math.divide_unsigned_64
                    bv := r0
                else
                    // BLEND_SCREEN: c_dst + c_src - (c_dst * c_src) / 4095
                    a0 := c_dst
                    a0 *= c_src
                    a0 += 2048
                    movi @a1, 4095
                    invoke math.divide_unsigned_64
                    bv := c_dst
                    bv += c_src
                    bv -= r0
                end

                // num = w_s * c_src + w_d * c_dst + w_b * bv + half_w
                t0 = mem64[stack + frame.w_s]
                t0 *= c_src
                t1 = mem64[stack + frame.w_d]
                t1 *= c_dst
                t0 += t1
                t1 = mem64[stack + frame.w_b]
                t1 *= bv
                t0 += t1
                t1 = mem64[stack + frame.half_w]
                a0 := t0
                a0 += t1
                a1 = mem64[stack + frame.w_out]
                invoke math.divide_unsigned_64
                if r0 >u 4095 then
                    r0 = 4095
                end
                a0 := r0
                invoke color.from_linear12

                if ch_s == 16 then
                    r0 <<= 16
                elseif ch_s == 8 then
                    r0 <<= 8
                end
                t0 = mem64[stack + frame.acc]
                t0 |= r0
                mem64[stack + frame.acc] = t0

                if ch_s == 0 then
                    ch_s = 32
                else
                    ch_s -= 8
                end
            end

            r0 = mem64[stack + frame.acc]
        end
        ret
    end

// lerp_srgb_premul(c0_argb: u32, c1_argb: u32, t_u16: u32) -> out_argb: u32
// Premultiplied encoded sRGB interpolation (for GVEC `space srgb` gradients, Spec 13 §7).
lerp_srgb_premul:
    do
        let c0_in @ abi.arg0, c1_in @ abi.arg1, t_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t_in:32 := t_in:32
        if t_in == 0 then
            r0:32 := c0_in:32
            ret
        end
        movi @t0, 65535
        if t_in >=u t0 then
            r0:32 := c1_in:32
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(c0_v: u64, c1_v: u64, half_w: u64), align 16
            let wt0 @ abi.s0, wt1 @ abi.s1, w_sum @ abi.s2, acc @ abi.s3, ch_s @ abi.s4, tmp @ abi.s5

            mem64[stack + frame.c0_v] = c0_in
            mem64[stack + frame.c1_v] = c1_in

            movi @t0, 65535
            t0 -= t_in
            wt0 := c0_in
            wt0 >>= 24
            wt0 &= 0xFF
            wt0 *= t0

            wt1 := c1_in
            wt1 >>= 24
            wt1 &= 0xFF
            wt1 *= t_in

            w_sum := wt0
            w_sum += wt1
            if w_sum == 0 then
                r0 = 0
                goto .done
            end
            t0 := w_sum
            t0 >>= 1
            mem64[stack + frame.half_w] = t0

            // out_a = (w_sum + 32767) / 65535
            a0 := w_sum
            movi @t0, 32767
            a0 += t0
            movi @a1, 65535
            invoke math.divide_unsigned_64
            if r0 >u 255 then
                r0 = 255
            end
            acc := r0
            acc <<= 24

            ch_s = 16
            while ch_s <=u 16 do
                t0 = mem64[stack + frame.c0_v]
                t1 = mem64[stack + frame.c1_v]
                if ch_s == 16 then
                    t0 >>= 16
                    t1 >>= 16
                elseif ch_s == 8 then
                    t0 >>= 8
                    t1 >>= 8
                end
                t0 &= 0xFF
                t1 &= 0xFF
                t0 *= wt0
                t1 *= wt1
                a0 := t0
                a0 += t1
                tmp = mem64[stack + frame.half_w]
                a0 += tmp
                a1 := w_sum
                invoke math.divide_unsigned_64
                if r0 >u 255 then
                    r0 = 255
                end
                if ch_s == 16 then
                    r0 <<= 16
                elseif ch_s == 8 then
                    r0 <<= 8
                end
                acc |= r0
                if ch_s == 0 then
                    ch_s = 32
                else
                    ch_s -= 8
                end
            end
            r0:32 := acc:32
        .done:
        end
        ret
    end

// eval_gradient(ctx: *RenderCtx, def_idx: u32, dev_x_px: i32, dev_y_px: i32) -> argb: u32
// Evaluates linear / radial / conic gradient at pixel center (dev_x_px + 0.5, dev_y_px + 0.5).
eval_gradient:
    do
        let ctx_in @ abi.arg0, idx_in @ abi.arg1, px_in @ abi.arg2, py_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(lx: i64, ly: i64, t_q16: i64, is_srgb: u64, st_base: u64, st_cnt: u64), align 16
            let ctx @ abi.s0, def @ abi.s1, dx_r @ abi.s2, dy @ abi.s3, g_dx @ abi.s4, g_dy @ abi.s5

            ctx := ctx_in
            idx_in:32 := idx_in:32
            t0 := idx_in
            t0 <<= 6                            // DefEntry.SIZE == 64
            def = mem64[ctx + RenderCtx.defs_ptr]
            def += t0

            // Map pixel center (px + 0.5, py + 0.5) via inv_ctm -> local (lx, ly)
            px_in <<= 32
            px_in >>>= 32
            px_in <<= 16
            movi @t0, math.FIXED_HALF
            px_in += t0

            py_in <<= 32
            py_in >>>= 32
            py_in <<= 16
            py_in += t0

            a0 := ctx
            a0 += RenderCtx.inv_ctm
            a1 := px_in
            a2 := py_in
            invoke mat_apply
            mem64[stack + frame.lx] = r0
            mem64[stack + frame.ly] = r1

            // Extract subkind & srgb flag
            t0 = mem8[def + DefEntry.subkind]
            t1 := t0
            t1 &= GRAD_FLAG_SRGB
            mem64[stack + frame.is_srgb] = t1
            t0 &= 3

            if t0 == GRAD_LINEAR then
                // Linear: p0=x1, p1=y1, p2=x2, p3=y2
                dx_r = mem64[stack + frame.lx]
                t1 = mem64[def + DefEntry.p0]
                dx_r -= t1                        // lx - x1
                dy = mem64[stack + frame.ly]
                t1 = mem64[def + DefEntry.p1]
                dy -= t1                        // ly - y1

                g_dx = mem64[def + DefEntry.p2]
                t1 = mem64[def + DefEntry.p0]
                g_dx -= t1                      // x2 - x1
                g_dy = mem64[def + DefEntry.p3]
                t1 = mem64[def + DefEntry.p1]
                g_dy -= t1                      // y2 - y1

                // Shift down if large so squares/dot products never overflow i64
                t0 := g_dx
                if t0 <s 0 then
                    t0 = -t0
                end
                t1 := g_dy
                if t1 <s 0 then
                    t1 = -t1
                end
                if t1 >u t0 then
                    t0 := t1
                end
                a0 := dx_r
                if a0 <s 0 then
                    a0 = -a0
                end
                if a0 >u t0 then
                    t0 := a0
                end
                a0 := dy
                if a0 <s 0 then
                    a0 = -a0
                end
                if a0 >u t0 then
                    t0 := a0
                end

                movi @t1, 0x200000              // 2^21 -> product <= 2^43, <<16 <= 2^59
                while t0 >u t1 do
                    t0 >>= 1
                    dx_r >>>= 1
                    dy >>>= 1
                    g_dx >>>= 1
                    g_dy >>>= 1
                end

                // den = g_dx^2 + g_dy^2
                t0 := g_dx
                t0 *= t0
                t1 := g_dy
                t1 *= t1
                t0 += t1
                if t0 == 0 then
                    movi @t1, math.FIXED_ONE
                    mem64[stack + frame.t_q16] = t1
                else
                    // num = dx * g_dx + dy * g_dy
                    a0 := dx_r
                    a0 *= g_dx
                    t1 := dy
                    t1 *= g_dy
                    a0 += t1
                    if a0 <=s 0 then
                        t1 = 0
                        mem64[stack + frame.t_q16] = t1
                    elseif a0 >=s t0 then
                        movi @t1, math.FIXED_ONE
                        mem64[stack + frame.t_q16] = t1
                    else
                        a0 <<= 16
                        a1 := t0
                        invoke math.divide_unsigned_64
                        mem64[stack + frame.t_q16] = r0
                    end
                end
            elseif t0 == GRAD_RADIAL then
                // Radial: p0=cx, p1=cy, p2=r (>0)
                dx_r = mem64[stack + frame.lx]
                t1 = mem64[def + DefEntry.p0]
                dx_r -= t1
                if dx_r <s 0 then
                    dx_r = -dx_r
                end
                dy = mem64[stack + frame.ly]
                t1 = mem64[def + DefEntry.p1]
                dy -= t1
                if dy <s 0 then
                    dy = -dy
                end
                g_dx = mem64[def + DefEntry.p2] // r

                // Scale down if dx or dy > 2^30
                t0 := dx_r
                if dy >u t0 then
                    t0 := dy
                end
                g_dy = 0
                movi @t1, 0x20000000
                while t0 >u t1 do
                    t0 >>= 1
                    dx_r >>= 1
                    dy >>= 1
                    g_dx >>= 1
                    g_dy += 1
                end
                if g_dx == 0 then
                    movi @t1, math.FIXED_ONE
                    mem64[stack + frame.t_q16] = t1
                else
                    a0 := dx_r
                    a0 *= dx_r
                    t1 := dy
                    t1 *= dy
                    a0 += t1
                    invoke math.isqrt_64        // dist in Q16 (shifted by g_dy)
                    if r0 >=u g_dx then
                        movi @t1, math.FIXED_ONE
                        mem64[stack + frame.t_q16] = t1
                    else
                        a0 := r0
                        a0 <<= 16
                        a1 := g_dx
                        invoke math.divide_unsigned_64
                        mem64[stack + frame.t_q16] = r0
                    end
                end
            else
                // GRAD_CONIC: p0=cx, p1=cy, p2=start_angle_deg_q16
                dx_r = mem64[stack + frame.lx]
                t1 = mem64[def + DefEntry.p0]
                dx_r -= t1
                dy = mem64[stack + frame.ly]
                t1 = mem64[def + DefEntry.p1]
                dy -= t1
                if dx_r == 0 then
                    if dy == 0 then
                        t0 = 0
                        mem64[stack + frame.t_q16] = t0
                        goto .eval_stops
                    end
                end
                a0 := dy
                a1 := dx_r
                invoke math.atan2_degrees_q16
                t0 = mem64[def + DefEntry.p2]
                r0 -= t0
                movi @t1, math.DEG_360_Q16
                dx_r := r0
                a0 := dx_r
                movi @a1, math.DEG_360_Q16
                invoke math.divide_signed_64
                movi @t1, math.DEG_360_Q16
                r0 *= t1
                dx_r -= r0
                if dx_r <s 0 then
                    dx_r += t1
                end
                if dx_r >=s t1 then
                    dx_r -= t1
                end
                // dx is in [0, 360*65536), so dx / 360 is t_q16 in [0, 65536)
                a0 := dx_r
                a1 = 360
                invoke math.divide_unsigned_64
                movi @t1, math.FIXED_ONE
                if r0 >u t1 then
                    r0 := t1
                end
                mem64[stack + frame.t_q16] = r0
            end

        .eval_stops:
            // Locate stop interval in ctx.stops_ptr[data_off .. data_off + data_len - 1]
            t0 = mem64[def + DefEntry.data_off]
            t0 <<= 4                            // GradStop.SIZE == 16
            t1 = mem64[ctx + RenderCtx.stops_ptr]
            t1 += t0
            mem64[stack + frame.st_base] = t1
            t0 = mem64[def + DefEntry.data_len]
            mem64[stack + frame.st_cnt] = t0

            dx_r = mem64[stack + frame.t_q16]     // t_q16 in [0..65536]
            // Find last stop k where stops[k].offset_q16 <= t_q16
            g_dx = 0                            // k = 0
            g_dy = 1                            // i = 1
            while g_dy <u t0 do
                a0 := g_dy
                a0 <<= 4
                a0 += t1
                a1 = mem64[a0 + GradStop.offset_q16]
                if a1 <=s dx_r then
                    g_dx := g_dy
                end
                g_dy += 1
            end

            // Check exact match or last stop (last stop at exact offset wins!)
            a0 := g_dx
            a0 <<= 4
            a0 += t1
            a1 = mem64[a0 + GradStop.offset_q16]
            t0 -= 1
            if g_dx >=u t0 then
                r0:32 = mem32[a0 + GradStop.argb]
                goto .done
            end
            if a1 == dx_r then
                r0:32 = mem32[a0 + GradStop.argb]
                goto .done
            end

            // Interpolate between stops[k] and stops[k+1]
            // u_u16 = ((t_q16 - o0) * 65535 + (span >> 1)) / span
            g_dy := g_dx
            g_dy += 1
            g_dy <<= 4
            g_dy += t1
            t0 = mem64[g_dy + GradStop.offset_q16]
            t0 -= a1                            // span (> 0 because stops[k+1].off > dx > o0)
            dx_r -= a1                          // t_q16 - o0
            movi @a0, 65535
            a0 *= dx_r
            a1 := t0
            a1 >>= 1
            a0 += a1
            a1 := t0
            invoke math.divide_unsigned_64
            a2 := r0

            t1 = mem64[stack + frame.st_base]
            a0 := g_dx
            a0 <<= 4
            a0 += t1
            a0:32 = mem32[a0 + GradStop.argb]
            a1:32 = mem32[g_dy + GradStop.argb]
            t0 = mem64[stack + frame.is_srgb]
            if t0 ~= 0 then
                invoke lerp_srgb_premul
            else
                invoke color.lerp_linear_rgb
            end
        .done:
        end
        ret
    end

// ============================================================================
// Shape Contour Builder & Curve/Arc Flattening (<= 1/16 px device deviation)
// ============================================================================

// shape_begin(ctx: *RenderCtx) -> ok: u64
// Resets point/contour counts and computes dev_ctm / inv_ctm / tol_local_q16.
shape_begin:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0
        let r0 @ abi.ret0
        let t0 @ abi.t0

        frame save abi.lr, abi.s0, align 16
            let ctx @ abi.s0
            ctx := ctx_in

            t0 = 0
            mem32[ctx + RenderCtx.pts_count] = t0:32
            mem32[ctx + RenderCtx.ctrs_count] = t0:32
            mem32[ctx + RenderCtx.edges_count] = t0:32

            a0 := ctx
            invoke compute_dev_ctm
        end
        ret
    end

// contour_add_pt(ctx: *RenderCtx, x_q16: i64, y_q16: i64) -> ok: u64
// Appends a local point to the active contour (growing capacity check against pts_cap).
contour_add_pt:
    do
        let ctx @ abi.arg0, x @ abi.arg1, y @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Check active contour exists
        t0:32 = mem32[ctx + RenderCtx.ctrs_count]
        if t0 == 0 then
            r0 = 0
            ret
        end

        // Check points capacity
        t0:32 = mem32[ctx + RenderCtx.pts_count]
        t1:32 = mem32[ctx + RenderCtx.pts_cap]
        if t0 >=u t1 then
            r0 = 0
            ret
        end

        // Store VecPoint at pts_ptr[pts_count]
        t1 := t0
        t1 <<= 4
        t0 = mem64[ctx + RenderCtx.pts_ptr]
        t1 += t0
        mem64[t1 + VecPoint.x] = x
        mem64[t1 + VecPoint.y] = y

        t0:32 = mem32[ctx + RenderCtx.pts_count]
        t0 += 1
        mem32[ctx + RenderCtx.pts_count] = t0:32

        // Increment active contour's point count
        t0:32 = mem32[ctx + RenderCtx.ctrs_count]
        t0 -= 1
        t0 <<= 4
        t1 = mem64[ctx + RenderCtx.ctrs_ptr]
        t1 += t0
        t0:32 = mem32[t1 + Contour.count]
        t0 += 1
        mem32[t1 + Contour.count] = t0:32

        r0 = 1
        ret
    end

// contour_begin(ctx: *RenderCtx, x_q16: i64, y_q16: i64) -> ok: u64
// Starts a new open contour at (x_q16, y_q16).
contour_begin:
    do
        let ctx @ abi.arg0, x @ abi.arg1, y @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t0:32 = mem32[ctx + RenderCtx.ctrs_count]
        t1:32 = mem32[ctx + RenderCtx.ctrs_cap]
        if t0 >=u t1 then
            r0 = 0
            ret
        end

        // Initialize Contour[ctrs_count]
        t1 := t0
        t1 <<= 4
        t0 = mem64[ctx + RenderCtx.ctrs_ptr]
        t1 += t0
        t0:32 = mem32[ctx + RenderCtx.pts_count]
        mem32[t1 + Contour.start] = t0:32
        t0 = 0
        mem32[t1 + Contour.count] = t0:32
        mem32[t1 + Contour.closed] = t0:32

        t0:32 = mem32[ctx + RenderCtx.ctrs_count]
        t0 += 1
        mem32[ctx + RenderCtx.ctrs_count] = t0:32

        tail_invoke contour_add_pt
    end

// contour_close_cur(ctx: *RenderCtx)
contour_close_cur:
    do
        let ctx @ abi.arg0
        let t0 @ abi.t0, t1 @ abi.t1

        t0:32 = mem32[ctx + RenderCtx.ctrs_count]
        if t0 ~= 0 then
            t0 -= 1
            t0 <<= 4
            t1 = mem64[ctx + RenderCtx.ctrs_ptr]
            t1 += t0
            t0 = 1
            mem32[t1 + Contour.closed] = t0:32
        end
        ret
    end

// flatten_quad(ctx: *RenderCtx, cx: i64, cy: i64, ex: i64, ey: i64) -> ok: u64
// Adaptive De Casteljau quadratic Bezier subdivision from current contour endpoint.
flatten_quad:
    do
        let ctx_in @ abi.arg0, cx_in @ abi.arg1, cy_in @ abi.arg2, ex_in @ abi.arg3, ey_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Iterative stack: 12 entries * 56 bytes (x0,y0,x1,y1,x2,y2,depth) = 672 B
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(stk: u8[672], tol4: i64, x0: i64, y0: i64, x1: i64, y1: i64, x2: i64, y2: i64, dep: u64), align 16
            let ctx @ abi.s0, sp_idx @ abi.s1, base @ abi.s2, ent @ abi.s3, mx @ abi.s4, my @ abi.s5
            ctx := ctx_in

            // Current point p0 = last point in pts_ptr
            t0:32 = mem32[ctx + RenderCtx.pts_count]
            if t0 == 0 then
                r0 = 0
                goto .done
            end
            t0 -= 1
            t0 <<= 4
            t1 = mem64[ctx + RenderCtx.pts_ptr]
            t1 += t0

            // tol4 = tol_local_q16 * 4 (since err = |p0 + p2 - 2*p1| / 4 <= tol)
            t0 = mem64[ctx + RenderCtx.tol_local_q16]
            t0 <<= 2
            mem64[stack + frame.tol4] = t0

            addr_stack @base, frame.stk
            t0 = mem64[t1 + VecPoint.x]
            mem64[base + 0] = t0
            t0 = mem64[t1 + VecPoint.y]
            mem64[base + 8] = t0
            mem64[base + 16] = cx_in
            mem64[base + 24] = cy_in
            mem64[base + 32] = ex_in
            mem64[base + 40] = ey_in
            t0 = 0
            mem64[base + 48] = t0
            sp_idx = 1

            while sp_idx ~= 0 do
                sp_idx -= 1
                ent := sp_idx
                movi @t0, 56
                ent *= t0
                ent += base

                t0 = mem64[ent + 0]
                mem64[stack + frame.x0] = t0
                t0 = mem64[ent + 8]
                mem64[stack + frame.y0] = t0
                t0 = mem64[ent + 16]
                mem64[stack + frame.x1] = t0
                t0 = mem64[ent + 24]
                mem64[stack + frame.y1] = t0
                t0 = mem64[ent + 32]
                mem64[stack + frame.x2] = t0
                t0 = mem64[ent + 40]
                mem64[stack + frame.y2] = t0
                t0 = mem64[ent + 48]
                mem64[stack + frame.dep] = t0

                // Flatness check: max(|x0 + x2 - 2*x1|, |y0 + y2 - 2*y1|) <= tol4 or dep >= 10
                mx = mem64[stack + frame.x0]
                t1 = mem64[stack + frame.x2]
                mx += t1
                t1 = mem64[stack + frame.x1]
                t1 <<= 1
                mx -= t1
                if mx <s 0 then
                    mx = -mx
                end

                my = mem64[stack + frame.y0]
                t1 = mem64[stack + frame.y2]
                my += t1
                t1 = mem64[stack + frame.y1]
                t1 <<= 1
                my -= t1
                if my <s 0 then
                    my = -my
                end
                if my >u mx then
                    mx := my
                end

                t1 = mem64[stack + frame.tol4]
                if t0 >=u 10 then
                    goto .emit_q
                end
                if mx <=u t1 then
                    goto .emit_q
                end
                if sp_idx >=u 10 then
                    goto .emit_q
                end

                // Subdivide at t = 0.5: push right half first, then left half on top!
                // m01 = (p0 + p1) >> 1, m12 = (p1 + p2) >> 1, m012 = (m01 + m12) >> 1
                // Right half: (m012, m12, p2, dep+1)
                // Left half:  (p0, m01, m012, dep+1)
                t0 = mem64[stack + frame.x0]
                t1 = mem64[stack + frame.x1]
                mx := t0
                mx += t1
                mx >>>= 1                       // m01x

                t0 = mem64[stack + frame.x1]
                t1 = mem64[stack + frame.x2]
                my := t0
                my += t1
                my >>>= 1                       // m12x

                t0 := mx
                t0 += my
                t0 >>>= 1                       // m012x

                // Store right half at ent (sp_idx), left half at ent + 56 (sp_idx + 1)
                mem64[ent + 0] = t0             // right.x0 = m012x
                mem64[ent + 16] = my            // right.x1 = m12x
                t1 = mem64[stack + frame.x2]
                mem64[ent + 32] = t1            // right.x2 = x2

                t1 = mem64[stack + frame.x0]
                mem64[ent + 56 + 0] = t1        // left.x0 = x0
                mem64[ent + 56 + 16] = mx       // left.x1 = m01x
                mem64[ent + 56 + 32] = t0       // left.x2 = m012x

                // Now Y coordinates
                t0 = mem64[stack + frame.y0]
                t1 = mem64[stack + frame.y1]
                mx := t0
                mx += t1
                mx >>>= 1                       // m01y

                t0 = mem64[stack + frame.y1]
                t1 = mem64[stack + frame.y2]
                my := t0
                my += t1
                my >>>= 1                       // m12y

                t0 := mx
                t0 += my
                t0 >>>= 1                       // m012y

                mem64[ent + 8] = t0             // right.y0 = m012y
                mem64[ent + 24] = my            // right.y1 = m12y
                t1 = mem64[stack + frame.y2]
                mem64[ent + 40] = t1            // right.y2 = y2

                t1 = mem64[stack + frame.y0]
                mem64[ent + 56 + 8] = t1        // left.y0 = y0
                mem64[ent + 56 + 24] = mx       // left.y1 = m01y
                mem64[ent + 56 + 40] = t0       // left.y2 = m012y

                t0 = mem64[stack + frame.dep]
                t0 += 1
                mem64[ent + 48] = t0
                mem64[ent + 56 + 48] = t0
                sp_idx += 2
                goto .next_q

            .emit_q:
                a0 := ctx
                a1 = mem64[stack + frame.x2]
                a2 = mem64[stack + frame.y2]
                invoke contour_add_pt
                if r0 == 0 then
                    goto .done
                end
            .next_q:
            end
            r0 = 1
        .done:
        end
        ret
    end

// flatten_cubic(ctx: *RenderCtx, args: *CubicArgs) -> ok: u64
// Adaptive De Casteljau cubic Bezier subdivision from current contour endpoint.
flatten_cubic:
    do
        let ctx_in @ abi.arg0, args_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Iterative stack: 12 entries * 72 bytes (x0,y0,x1,y1,x2,y2,x3,y3,dep) = 864 B
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(stk: u8[864], tol16: i64, x0: i64, y0: i64, x1: i64, y1: i64, x2: i64, y2: i64, x3: i64, y3: i64, dep: u64, m12: i64), align 16
            let ctx @ abi.s0, sp_idx @ abi.s1, base @ abi.s2, ent @ abi.s3, val0 @ abi.s4, val1 @ abi.s5
            ctx := ctx_in

            t0:32 = mem32[ctx + RenderCtx.pts_count]
            if t0 == 0 then
                r0 = 0
                goto .done
            end
            t0 -= 1
            t0 <<= 4
            t1 = mem64[ctx + RenderCtx.pts_ptr]
            t1 += t0

            // tol16 = tol_local_q16 * 16 (since cubic max deviation <= max(d1, d2) / 16)
            t0 = mem64[ctx + RenderCtx.tol_local_q16]
            t0 <<= 4
            mem64[stack + frame.tol16] = t0

            addr_stack @base, frame.stk
            t0 = mem64[t1 + VecPoint.x]
            mem64[base + 0] = t0
            t0 = mem64[t1 + VecPoint.y]
            mem64[base + 8] = t0
            t0 = mem64[args_in + CubicArgs.c1x]
            mem64[base + 16] = t0
            t0 = mem64[args_in + CubicArgs.c1y]
            mem64[base + 24] = t0
            t0 = mem64[args_in + CubicArgs.c2x]
            mem64[base + 32] = t0
            t0 = mem64[args_in + CubicArgs.c2y]
            mem64[base + 40] = t0
            t0 = mem64[args_in + CubicArgs.ex]
            mem64[base + 48] = t0
            t0 = mem64[args_in + CubicArgs.ey]
            mem64[base + 56] = t0
            t0 = 0
            mem64[base + 64] = t0
            sp_idx = 1

            while sp_idx ~= 0 do
                sp_idx -= 1
                ent := sp_idx
                movi @t0, 72
                ent *= t0
                ent += base

                t0 = mem64[ent + 0]
                mem64[stack + frame.x0] = t0
                t0 = mem64[ent + 8]
                mem64[stack + frame.y0] = t0
                t0 = mem64[ent + 16]
                mem64[stack + frame.x1] = t0
                t0 = mem64[ent + 24]
                mem64[stack + frame.y1] = t0
                t0 = mem64[ent + 32]
                mem64[stack + frame.x2] = t0
                t0 = mem64[ent + 40]
                mem64[stack + frame.y2] = t0
                t0 = mem64[ent + 48]
                mem64[stack + frame.x3] = t0
                t0 = mem64[ent + 56]
                mem64[stack + frame.y3] = t0
                t0 = mem64[ent + 64]
                mem64[stack + frame.dep] = t0

                if t0 >=u 10 then
                    goto .emit_c
                end
                if sp_idx >=u 10 then
                    goto .emit_c
                end

                // Wang/Hain flatness: max(|3*x1 - 2*x0 - x3|, |3*y1 - 2*y0 - y3|, |3*x2 - x0 - 2*x3|, |3*y2 - y0 - 2*y3|) <= tol16
                val0 = mem64[stack + frame.x1]
                t1 := val0
                val0 <<= 1
                val0 += t1                        // 3*x1
                t1 = mem64[stack + frame.x0]
                t1 <<= 1
                val0 -= t1
                t1 = mem64[stack + frame.x3]
                val0 -= t1
                if val0 <s 0 then
                    val0 = -val0
                end

                val1 = mem64[stack + frame.y1]
                t1 := val1
                val1 <<= 1
                val1 += t1
                t1 = mem64[stack + frame.y0]
                t1 <<= 1
                val1 -= t1
                t1 = mem64[stack + frame.y3]
                val1 -= t1
                if val1 <s 0 then
                    val1 = -val1
                end
                if val1 >u val0 then
                    val0 := val1
                end

                val1 = mem64[stack + frame.x2]
                t1 := val1
                val1 <<= 1
                val1 += t1
                t1 = mem64[stack + frame.x0]
                val1 -= t1
                t1 = mem64[stack + frame.x3]
                t1 <<= 1
                val1 -= t1
                if val1 <s 0 then
                    val1 = -val1
                end
                if val1 >u val0 then
                    val0 := val1
                end

                val1 = mem64[stack + frame.y2]
                t1 := val1
                val1 <<= 1
                val1 += t1
                t1 = mem64[stack + frame.y0]
                val1 -= t1
                t1 = mem64[stack + frame.y3]
                t1 <<= 1
                val1 -= t1
                if val1 <s 0 then
                    val1 = -val1
                end
                if val1 >u val0 then
                    val0 := val1
                end

                t1 = mem64[stack + frame.tol16]
                if val0 <=u t1 then
                    goto .emit_c
                end

                // Subdivide X:
                // m01 = (x0+x1)>>1, m12 = (x1+x2)>>1, m23 = (x2+x3)>>1
                // m012 = (m01+m12)>>1, m123 = (m12+m23)>>1, mid = (m012+m123)>>1
                t0 = mem64[stack + frame.x1]
                t1 = mem64[stack + frame.x2]
                t0 += t1
                t0 >>>= 1
                mem64[stack + frame.m12] = t0

                val0 = mem64[stack + frame.x0]
                t1 = mem64[stack + frame.x1]
                val0 += t1
                val0 >>>= 1                       // m01
                mem64[ent + 72 + 16] = val0       // left.x1 = m01

                val1 = mem64[stack + frame.x2]
                t1 = mem64[stack + frame.x3]
                val1 += t1
                val1 >>>= 1                       // m23
                mem64[ent + 32] = val1            // right.x2 = m23

                val0 += t0
                val0 >>>= 1                       // m012
                mem64[ent + 72 + 32] = val0       // left.x2 = m012

                val1 += t0
                val1 >>>= 1                       // m123
                mem64[ent + 16] = val1            // right.x1 = m123

                val0 += val1
                val0 >>>= 1                       // mid
                mem64[ent + 0] = val0             // right.x0 = mid
                mem64[ent + 72 + 48] = val0       // left.x3 = mid

                t0 = mem64[stack + frame.x0]
                mem64[ent + 72 + 0] = t0        // left.x0 = x0
                t0 = mem64[stack + frame.x3]
                mem64[ent + 48] = t0            // right.x3 = x3

                // Subdivide Y:
                t0 = mem64[stack + frame.y1]
                t1 = mem64[stack + frame.y2]
                t0 += t1
                t0 >>>= 1
                mem64[stack + frame.m12] = t0

                val0 = mem64[stack + frame.y0]
                t1 = mem64[stack + frame.y1]
                val0 += t1
                val0 >>>= 1
                mem64[ent + 72 + 24] = val0

                val1 = mem64[stack + frame.y2]
                t1 = mem64[stack + frame.y3]
                val1 += t1
                val1 >>>= 1
                mem64[ent + 40] = val1

                val0 += t0
                val0 >>>= 1
                mem64[ent + 72 + 40] = val0

                val1 += t0
                val1 >>>= 1
                mem64[ent + 24] = val1

                val0 += val1
                val0 >>>= 1
                mem64[ent + 8] = val0
                mem64[ent + 72 + 56] = val0

                t0 = mem64[stack + frame.y0]
                mem64[ent + 72 + 8] = t0
                t0 = mem64[stack + frame.y3]
                mem64[ent + 56] = t0

                t0 = mem64[stack + frame.dep]
                t0 += 1
                mem64[ent + 64] = t0
                mem64[ent + 72 + 64] = t0
                sp_idx += 2
                goto .next_c

            .emit_c:
                a0 := ctx
                a1 = mem64[stack + frame.x3]
                a2 = mem64[stack + frame.y3]
                invoke contour_add_pt
                if r0 == 0 then
                    goto .done
                end
            .next_c:
            end
            r0 = 1
        .done:
        end
        ret
    end

// flatten_arc(ctx: *RenderCtx, args: *ArcArgs) -> ok: u64
// Exact pure-integer SVG 1.1 F.6.5 endpoint-to-center elliptical arc conversion & subdivision.
flatten_arc:
    do
        let ctx_in @ abi.arg0, args_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(x1: i64, y1: i64, x2: i64, y2: i64, rx: i64, ry: i64, cphi: i64, sphi: i64, x1p: i64, y1p: i64, cxp: i64, cyp: i64, cx: i64, cy: i64, th1: i64, dth: i64, steps: u64, large: u64, sweep: u64, scale_n: i64, nrx: i64, nry: i64, nx1: i64, ny1: i64), align 16
            let ctx @ abi.s0, k @ abi.s1, ca @ abi.s2, sa @ abi.s3, px @ abi.s4, py @ abi.s5
            ctx := ctx_in

            t0:32 = mem32[ctx + RenderCtx.pts_count]
            if t0 == 0 then
                r0 = 0
                goto .done
            end
            t0 -= 1
            t0 <<= 4
            t1 = mem64[ctx + RenderCtx.pts_ptr]
            t1 += t0
            t0 = mem64[t1 + VecPoint.x]
            mem64[stack + frame.x1] = t0
            t0 = mem64[t1 + VecPoint.y]
            mem64[stack + frame.y1] = t0

            t0 = mem64[args_in + ArcArgs.ex]
            mem64[stack + frame.x2] = t0
            t0 = mem64[args_in + ArcArgs.ey]
            mem64[stack + frame.y2] = t0
            t0 = mem64[args_in + ArcArgs.rx]
            mem64[stack + frame.rx] = t0
            t0 = mem64[args_in + ArcArgs.ry]
            mem64[stack + frame.ry] = t0
            t0:32 = mem32[args_in + ArcArgs.large]
            mem64[stack + frame.large] = t0
            t0:32 = mem32[args_in + ArcArgs.sweep]
            mem64[stack + frame.sweep] = t0

            // Zero-length arc -> contribute no segment
            t0 = mem64[stack + frame.x1]
            t1 = mem64[stack + frame.x2]
            if t0 == t1 then
                t0 = mem64[stack + frame.y1]
                t1 = mem64[stack + frame.y2]
                if t0 == t1 then
                    r0 = 1
                    goto .done
                end
            end

            // Zero radius -> degenerate to straight line
            t0 = mem64[stack + frame.rx]
            t1 = mem64[stack + frame.ry]
            if t0 == 0 then
                goto .line_fallback
            end
            if t1 == 0 then
                goto .line_fallback
            end

            // cos(phi), sin(phi)
            k = mem64[args_in + ArcArgs.rot_deg]
            a0 := k
            invoke math.cosine_degrees_q16
            mem64[stack + frame.cphi] = r0
            a0 := k
            invoke math.sine_degrees_q16
            mem64[stack + frame.sphi] = r0

            // dx2 = (x1 - x2) / 2, dy2 = (y1 - y2) / 2
            px = mem64[stack + frame.x1]
            t0 = mem64[stack + frame.x2]
            px -= t0
            px >>>= 1
            py = mem64[stack + frame.y1]
            t0 = mem64[stack + frame.y2]
            py -= t0
            py >>>= 1

            // x1p = cphi*dx2 + sphi*dy2, y1p = -sphi*dx2 + cphi*dy2
            a0 = mem64[stack + frame.cphi]
            a1 := px
            invoke math.fixed_mul_q16
            ca := r0
            a0 = mem64[stack + frame.sphi]
            a1 := py
            invoke math.fixed_mul_q16
            ca += r0
            mem64[stack + frame.x1p] = ca

            a0 = mem64[stack + frame.sphi]
            a1 := px
            invoke math.fixed_mul_q16
            sa := r0
            sa = -sa
            a0 = mem64[stack + frame.cphi]
            a1 := py
            invoke math.fixed_mul_q16
            sa += r0
            mem64[stack + frame.y1p] = sa

            // Normalize (rx, ry, x1p, y1p) by max abs into [-1, +1] Q16 so squares never overflow!
            t0 = mem64[stack + frame.rx]
            t1 = mem64[stack + frame.ry]
            if t1 >u t0 then
                t0 := t1
            end
            t1 := ca
            if t1 <s 0 then
                t1 = -t1
            end
            if t1 >u t0 then
                t0 := t1
            end
            t1 := sa
            if t1 <s 0 then
                t1 = -t1
            end
            if t1 >u t0 then
                t0 := t1
            end
            if t0 == 0 then
                goto .line_fallback
            end
            mem64[stack + frame.scale_n] = t0

            a0 = mem64[stack + frame.rx]
            a1 := t0
            invoke math.fixed_div_q16
            mem64[stack + frame.nrx] = r0

            a0 = mem64[stack + frame.ry]
            a1 = mem64[stack + frame.scale_n]
            invoke math.fixed_div_q16
            mem64[stack + frame.nry] = r0

            a0 = mem64[stack + frame.x1p]
            a1 = mem64[stack + frame.scale_n]
            invoke math.fixed_div_q16
            mem64[stack + frame.nx1] = r0

            a0 = mem64[stack + frame.y1p]
            a1 = mem64[stack + frame.scale_n]
            invoke math.fixed_div_q16
            mem64[stack + frame.ny1] = r0

            // Ensure radii are large enough: lam = (nx1/nrx)^2 + (ny1/nry)^2 (in Q16)
            // Guard tiny normalized radii
            t0 = mem64[stack + frame.nrx]
            t1 = mem64[stack + frame.nry]
            if t0 == 0 then
                goto .line_fallback
            end
            if t1 == 0 then
                goto .line_fallback
            end

            a0 = mem64[stack + frame.nx1]
            a1 := t0
            invoke math.fixed_div_q16
            if r1 ~= 0 then
                goto .line_fallback
            end
            ca := r0
            a0 := ca
            a1 := ca
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .line_fallback
            end
            px := r0

            a0 = mem64[stack + frame.ny1]
            a1 = mem64[stack + frame.nry]
            invoke math.fixed_div_q16
            if r1 ~= 0 then
                goto .line_fallback
            end
            sa := r0
            a0 := sa
            a1 := sa
            invoke math.fixed_mul_q16
            if r1 ~= 0 then
                goto .line_fallback
            end
            px += r0                            // lam_q16

            movi @t0, math.FIXED_ONE
            if px >u t0 then
                // Scale rx, ry, nrx, nry up by sqrt(lam_q16) in Q16
                a0 := px
                a0 <<= 16
                invoke math.isqrt_64            // s_q16
                ca := r0

                a0 = mem64[stack + frame.rx]
                a1 := ca
                invoke math.fixed_mul_q16
                mem64[stack + frame.rx] = r0

                a0 = mem64[stack + frame.ry]
                a1 := ca
                invoke math.fixed_mul_q16
                mem64[stack + frame.ry] = r0

                a0 = mem64[stack + frame.nrx]
                a1 := ca
                invoke math.fixed_mul_q16
                mem64[stack + frame.nrx] = r0

                a0 = mem64[stack + frame.nry]
                a1 := ca
                invoke math.fixed_mul_q16
                mem64[stack + frame.nry] = r0

                // Center is at midpoint (cxp = 0, cyp = 0) when radii were scaled up!
                t0 = 0
                mem64[stack + frame.cxp] = t0
                mem64[stack + frame.cyp] = t0
            else
                // Compute coef = sqrt(max(0, (1 - lam) / lam)) in Q16!
                // Note: ((rx*ry)^2 - (rx*y1p)^2 - (ry*x1p)^2) / ((rx*y1p)^2 + (ry*x1p)^2) == (1 - lam) / lam !!
                // WHOA — algebraically exact and immune to tiny-radius underflow!
                if px == 0 then
                    t0 = 0
                    mem64[stack + frame.cxp] = t0
                    mem64[stack + frame.cyp] = t0
                else
                    movi @a0, math.FIXED_ONE
                    a0 -= px                    // 1 - lam (>= 0)
                    a1 := px                    // lam (> 0)
                    invoke math.fixed_div_q16
                    if r1 ~= 0 then
                        r0 = 0
                    end
                    a0 := r0
                    a0 <<= 16
                    invoke math.isqrt_64        // coef_q16 >= 0
                    t0 = mem64[stack + frame.large]
                    t1 = mem64[stack + frame.sweep]
                    if t0 == t1 then
                        r0 = -r0
                    end
                    ca := r0                    // signed coef_q16

                    // cxp = coef * (rx * y1p / ry), cyp = -coef * (ry * x1p / rx)
                    a0 = mem64[stack + frame.nrx]
                    a1 = mem64[stack + frame.nry]
                    invoke math.fixed_div_q16   // rx / ry
                    a0 := r0
                    a1 = mem64[stack + frame.y1p]
                    invoke math.fixed_mul_q16
                    a1 := r0
                    a0 := ca
                    invoke math.fixed_mul_q16
                    mem64[stack + frame.cxp] = r0

                    a0 = mem64[stack + frame.nry]
                    a1 = mem64[stack + frame.nrx]
                    invoke math.fixed_div_q16   // ry / rx
                    a0 := r0
                    a1 = mem64[stack + frame.x1p]
                    invoke math.fixed_mul_q16
                    a1 := r0
                    a0 := ca
                    a0 = -a0
                    invoke math.fixed_mul_q16
                    mem64[stack + frame.cyp] = r0
                end
            end

            // Transform center back: cx = cphi*cxp - sphi*cyp + (x1+x2)/2, cy = sphi*cxp + cphi*cyp + (y1+y2)/2
            a0 = mem64[stack + frame.cphi]
            a1 = mem64[stack + frame.cxp]
            invoke math.fixed_mul_q16
            ca := r0
            a0 = mem64[stack + frame.sphi]
            a1 = mem64[stack + frame.cyp]
            invoke math.fixed_mul_q16
            ca -= r0
            t0 = mem64[stack + frame.x1]
            t1 = mem64[stack + frame.x2]
            t0 += t1
            t0 >>>= 1
            ca += t0
            mem64[stack + frame.cx] = ca

            a0 = mem64[stack + frame.sphi]
            a1 = mem64[stack + frame.cxp]
            invoke math.fixed_mul_q16
            sa := r0
            a0 = mem64[stack + frame.cphi]
            a1 = mem64[stack + frame.cyp]
            invoke math.fixed_mul_q16
            sa += r0
            t0 = mem64[stack + frame.y1]
            t1 = mem64[stack + frame.y2]
            t0 += t1
            t0 >>>= 1
            sa += t0
            mem64[stack + frame.cy] = sa

            // Start & end angles: theta1 = atan2((y1p - cyp)/ry, (x1p - cxp)/rx)
            a0 = mem64[stack + frame.x1p]
            t0 = mem64[stack + frame.cxp]
            a0 -= t0
            a1 = mem64[stack + frame.rx]
            invoke math.fixed_div_q16
            px := r0                            // ux

            a0 = mem64[stack + frame.y1p]
            t0 = mem64[stack + frame.cyp]
            a0 -= t0
            a1 = mem64[stack + frame.ry]
            invoke math.fixed_div_q16
            py := r0                            // uy

            a0 := py
            a1 := px
            invoke math.atan2_degrees_q16
            mem64[stack + frame.th1] = r0

            // End angle: theta2 = atan2((-y1p - cyp)/ry, (-x1p - cxp)/rx)
            a0 = mem64[stack + frame.x1p]
            a0 = -a0
            t0 = mem64[stack + frame.cxp]
            a0 -= t0
            a1 = mem64[stack + frame.rx]
            invoke math.fixed_div_q16
            px := r0

            a0 = mem64[stack + frame.y1p]
            a0 = -a0
            t0 = mem64[stack + frame.cyp]
            a0 -= t0
            a1 = mem64[stack + frame.ry]
            invoke math.fixed_div_q16
            py := r0

            a0 := py
            a1 := px
            invoke math.atan2_degrees_q16
            t0 = mem64[stack + frame.th1]
            r0 -= t0                            // dth = th2 - th1 in (-360, 360)

            movi @t1, math.DEG_360_Q16
            t0 = mem64[stack + frame.sweep]
            if t0 ~= 0 then
                // sweep=1 -> dth in (0, 360]
                if r0 <=s 0 then
                    r0 += t1
                end
            else
                // sweep=0 -> dth in [-360, 0)
                if r0 >=s 0 then
                    r0 -= t1
                end
            end
            mem64[stack + frame.dth] = r0

            // Choose step count N in [6, 128] so sagitta <= 1/16 px
            // Rough dev radius = max(rx, ry) / tol_local_q16 (where tol_local = 1/16 px in local units)
            t0 = mem64[stack + frame.rx]
            t1 = mem64[stack + frame.ry]
            if t1 >u t0 then
                t0 := t1
            end
            a0 := t0
            a1 = mem64[ctx + RenderCtx.tol_local_q16]
            invoke math.divide_unsigned_64      // R_sixteenths = 16 * R_dev
            a0 := r0
            invoke math.isqrt_64                // sqrt(16*R_dev) = 4*sqrt(R_dev)
            // N = max(6, min(128, (|dth_deg| * 4*sqrt(R_dev)) / 360 + 2))
            t0 = mem64[stack + frame.dth]
            if t0 <s 0 then
                t0 = -t0
            end
            t0 >>= 16                           // |dth| in degrees
            t1 := r0
            a0 := t0
            a0 *= t1
            a1 = 180
            invoke math.divide_unsigned_64
            r0 += 4
            if r0 <u 6 then
                r0 = 6
            end
            if r0 >u 128 then
                r0 = 128
            end
            mem64[stack + frame.steps] = r0

            // Emit steps - 1 intermediate points, then exact (x2, y2)
            k = 1
            while k <u r0 do
                // ang = th1 + dth * k / steps
                a0 = mem64[stack + frame.dth]
                a0 *= k
                a1 = mem64[stack + frame.steps]
                invoke math.divide_signed_64
                t0 = mem64[stack + frame.th1]
                r0 += t0
                px := r0                        // ang

                a0 := px
                invoke math.cosine_degrees_q16
                a0 := r0
                a1 = mem64[stack + frame.rx]
                invoke math.fixed_mul_q16
                ca := r0                        // rx * cos(ang)

                a0 := px
                invoke math.sine_degrees_q16
                a0 := r0
                a1 = mem64[stack + frame.ry]
                invoke math.fixed_mul_q16
                sa := r0                        // ry * sin(ang)

                // pt_x = cx + cphi*ca - sphi*sa, pt_y = cy + sphi*ca + cphi*sa
                a0 = mem64[stack + frame.cphi]
                a1 := ca
                invoke math.fixed_mul_q16
                px := r0
                a0 = mem64[stack + frame.sphi]
                a1 := sa
                invoke math.fixed_mul_q16
                px -= r0
                t0 = mem64[stack + frame.cx]
                px += t0

                a0 = mem64[stack + frame.sphi]
                a1 := ca
                invoke math.fixed_mul_q16
                py := r0
                a0 = mem64[stack + frame.cphi]
                a1 := sa
                invoke math.fixed_mul_q16
                py += r0
                t0 = mem64[stack + frame.cy]
                py += t0

                a0 := ctx
                a1 := px
                a2 := py
                invoke contour_add_pt
                if r0 == 0 then
                    goto .done
                end

                k += 1
                r0 = mem64[stack + frame.steps]
            end

        .line_fallback:
            a0 := ctx
            a1 = mem64[stack + frame.x2]
            a2 = mem64[stack + frame.y2]
            invoke contour_add_pt
        .done:
        end
        ret
    end

// build_rect(ctx: *RenderCtx, x: i64, y: i64, w: i64, h: i64) -> ok: u64
build_rect:
    do
        let ctx_in @ abi.arg0, x_in @ abi.arg1, y_in @ abi.arg2, w_in @ abi.arg3, h_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            let ctx @ abi.s0, px0 @ abi.s1, y0 @ abi.s2, px1 @ abi.s3, y1 @ abi.s4
            ctx := ctx_in
            px0 := x_in
            y0 := y_in
            px1 := x_in
            px1 += w_in
            y1 := y_in
            y1 += h_in

            a0 := ctx
            invoke shape_begin
            if r0 == 0 then
                goto .done
            end

            a0 := ctx
            a1 := px0
            a2 := y0
            invoke contour_begin
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            a1 := px1
            a2 := y0
            invoke contour_add_pt
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            a1 := px1
            a2 := y1
            invoke contour_add_pt
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            a1 := px0
            a2 := y1
            invoke contour_add_pt
            if r0 == 0 then
                goto .done
            end
            a0 := ctx
            invoke contour_close_cur
            r0 = 1
        .done:
        end
        ret
    end

// build_roundrect(ctx: *RenderCtx, args: *RoundRectArgs) -> ok: u64
// Handles both `roundrect` (circular corners) and `squircle` (superellipse exponent 4: sqrt(cos), sqrt(sin)).
build_roundrect:
    do
        let ctx_in @ abi.arg0, args_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(x0: i64, y0: i64, x1: i64, y1: i64, r: i64, is_sq: u64, segs: u64, corner: u64, c_x: i64, c_y: i64, sx: i64, sy: i64), align 16
            let ctx @ abi.s0, k @ abi.s1, ang @ abi.s2, ox @ abi.s3, oy @ abi.s4, started @ abi.s5
            ctx := ctx_in

            t0 = mem64[args_in + RoundRectArgs.r]
            if t0 == 0 then
                a0 := ctx
                a1 = mem64[args_in + RoundRectArgs.x]
                a2 = mem64[args_in + RoundRectArgs.y]
                a3 = mem64[args_in + RoundRectArgs.w]
                a4 = mem64[args_in + RoundRectArgs.h]
                invoke build_rect
                goto .done
            end

            t1 = mem64[args_in + RoundRectArgs.x]
            mem64[stack + frame.x0] = t1
            a0 = mem64[args_in + RoundRectArgs.w]
            t1 += a0
            mem64[stack + frame.x1] = t1

            t1 = mem64[args_in + RoundRectArgs.y]
            mem64[stack + frame.y0] = t1
            a0 = mem64[args_in + RoundRectArgs.h]
            t1 += a0
            mem64[stack + frame.y1] = t1

            mem64[stack + frame.r] = t0
            t0 = mem64[args_in + RoundRectArgs.is_squircle]
            mem64[stack + frame.is_sq] = t0

            a0 := ctx
            invoke shape_begin
            if r0 == 0 then
                goto .done
            end

            // Steps per 90-degree corner: max(8, min(48, sqrt(r / tol_local) + 4))
            a0 = mem64[stack + frame.r]
            a1 = mem64[ctx + RenderCtx.tol_local_q16]
            invoke math.divide_unsigned_64
            a0 := r0
            invoke math.isqrt_64
            r0 += 4
            if r0 <u 8 then
                r0 = 8
            end
            if r0 >u 48 then
                r0 = 48
            end
            mem64[stack + frame.segs] = r0

            // 4 corners in CW y-down order:
            //   0: Top-Right    center=(x1-r, y0+r), angle 270 -> 360 (u=cos, v=sin -> (+u, -v) from t=90..0)
            //   1: Bottom-Right center=(x1-r, y1-r), angle 0 -> 90    ((+u, +v) from t=0..90)
            //   2: Bottom-Left  center=(x0+r, y1-r), angle 90 -> 180  ((-u, +v) from t=90..0)
            //   3: Top-Left     center=(x0+r, y0+r), angle 180 -> 270 ((-u, -v) from t=0..90)
            started = 0
            t0 = 0
            mem64[stack + frame.corner] = t0
            while t0 <u 4 do
                if t0 == 0 then
                    // Top-Right: (x1-r, y0+r), sx=+1, sy=-1, t: 90 -> 0
                    t1 = mem64[stack + frame.x1]
                    a0 = mem64[stack + frame.r]
                    t1 -= a0
                    mem64[stack + frame.c_x] = t1
                    t1 = mem64[stack + frame.y0]
                    t1 += a0
                    mem64[stack + frame.c_y] = t1
                    a0 = 1
                    mem64[stack + frame.sx] = a0
                    a0 = -1
                    mem64[stack + frame.sy] = a0
                elseif t0 == 1 then
                    // Bottom-Right: (x1-r, y1-r), sx=+1, sy=+1, t: 0 -> 90
                    t1 = mem64[stack + frame.x1]
                    a0 = mem64[stack + frame.r]
                    t1 -= a0
                    mem64[stack + frame.c_x] = t1
                    t1 = mem64[stack + frame.y1]
                    t1 -= a0
                    mem64[stack + frame.c_y] = t1
                    a0 = 1
                    mem64[stack + frame.sx] = a0
                    mem64[stack + frame.sy] = a0
                elseif t0 == 2 then
                    // Bottom-Left: (x0+r, y1-r), sx=-1, sy=+1, t: 90 -> 0
                    t1 = mem64[stack + frame.x0]
                    a0 = mem64[stack + frame.r]
                    t1 += a0
                    mem64[stack + frame.c_x] = t1
                    t1 = mem64[stack + frame.y1]
                    t1 -= a0
                    mem64[stack + frame.c_y] = t1
                    a0 = -1
                    mem64[stack + frame.sx] = a0
                    a0 = 1
                    mem64[stack + frame.sy] = a0
                else
                    // Top-Left: (x0+r, y0+r), sx=-1, sy=-1, t: 0 -> 90
                    t1 = mem64[stack + frame.x0]
                    a0 = mem64[stack + frame.r]
                    t1 += a0
                    mem64[stack + frame.c_x] = t1
                    t1 = mem64[stack + frame.y0]
                    t1 += a0
                    mem64[stack + frame.c_y] = t1
                    a0 = -1
                    mem64[stack + frame.sx] = a0
                    mem64[stack + frame.sy] = a0
                end

                k = 0
                t1 = mem64[stack + frame.segs]
                while k <=u t1 do
                    // Even corner (0, 2): t goes 90 -> 0; odd corner (1, 3): t goes 0 -> 90
                    a0 = mem64[stack + frame.corner]
                    a0 &= 1
                    if a0 == 0 then
                        ang := t1
                        ang -= k
                    else
                        ang := k
                    end
                    movi @a0, math.DEG_90_Q16
                    a0 *= ang
                    a1 := t1
                    invoke math.divide_unsigned_64
                    ang := r0                   // angle in [0, 90 deg] Q16

                    a0 := ang
                    invoke math.cosine_degrees_q16
                    if r0 <s 0 then
                        r0 = 0
                    end
                    t0 = mem64[stack + frame.is_sq]
                    if t0 ~= 0 then
                        // Squircle n=4: sqrt(cos(ang)) in Q16 = isqrt(cos_q16 << 16)
                        a0 := r0
                        a0 <<= 16
                        invoke math.isqrt_64
                    end
                    a0 := r0
                    a1 = mem64[stack + frame.r]
                    invoke math.fixed_mul_q16
                    ox := r0

                    a0 := ang
                    invoke math.sine_degrees_q16
                    if r0 <s 0 then
                        r0 = 0
                    end
                    t0 = mem64[stack + frame.is_sq]
                    if t0 ~= 0 then
                        a0 := r0
                        a0 <<= 16
                        invoke math.isqrt_64
                    end
                    a0 := r0
                    a1 = mem64[stack + frame.r]
                    invoke math.fixed_mul_q16
                    oy := r0

                    t0 = mem64[stack + frame.sx]
                    if t0 <s 0 then
                        ox = -ox
                    end
                    t0 = mem64[stack + frame.sy]
                    if t0 <s 0 then
                        oy = -oy
                    end
                    t0 = mem64[stack + frame.c_x]
                    ox += t0
                    t0 = mem64[stack + frame.c_y]
                    oy += t0

                    a0 := ctx
                    a1 := ox
                    a2 := oy
                    if started == 0 then
                        started = 1
                        invoke contour_begin
                    else
                        invoke contour_add_pt
                    end
                    if r0 == 0 then
                        goto .done
                    end

                    k += 1
                    t1 = mem64[stack + frame.segs]
                end

                t0 = mem64[stack + frame.corner]
                t0 += 1
                mem64[stack + frame.corner] = t0
            end

            a0 := ctx
            invoke contour_close_cur
            r0 = 1
        .done:
        end
        ret
    end

// build_ellipse(ctx: *RenderCtx, cx: i64, cy: i64, rx: i64, ry: i64) -> ok: u64
build_ellipse:
    do
        let ctx_in @ abi.arg0, cx_in @ abi.arg1, cy_in @ abi.arg2, rx_in @ abi.arg3, ry_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(segs: u64, k: u64, ang: i64), align 16
            let ctx @ abi.s0, cx_r @ abi.s1, cy @ abi.s2, rx @ abi.s3, ry @ abi.s4, px @ abi.s5
            ctx := ctx_in
            cx_r := cx_in
            cy := cy_in
            rx := rx_in
            ry := ry_in

            a0 := ctx
            invoke shape_begin
            if r0 == 0 then
                goto .done
            end

            // Choose step count N in [24, 192]
            t0 := rx
            if ry >u t0 then
                t0 := ry
            end
            a0 := t0
            a1 = mem64[ctx + RenderCtx.tol_local_q16]
            invoke math.divide_unsigned_64
            a0 := r0
            invoke math.isqrt_64
            t0 = 6
            r0 *= t0
            if r0 <u 24 then
                r0 = 24
            end
            if r0 >u 192 then
                r0 = 192
            end
            mem64[stack + frame.segs] = r0

            t0 = 0
            mem64[stack + frame.k] = t0
            while t0 <u r0 do
                a1 := r0
                movi @a0, math.DEG_360_Q16
                a0 *= t0
                invoke math.divide_unsigned_64
                mem64[stack + frame.ang] = r0

                a0 := r0
                invoke math.cosine_degrees_q16
                a0 := r0
                a1 := rx
                invoke math.fixed_mul_q16
                px := r0
                px += cx_r

                a0 = mem64[stack + frame.ang]
                invoke math.sine_degrees_q16
                a0 := r0
                a1 := ry
                invoke math.fixed_mul_q16
                r0 += cy

                a2 := r0
                a0 := ctx
                a1 := px
                t0 = mem64[stack + frame.k]
                if t0 == 0 then
                    invoke contour_begin
                else
                    invoke contour_add_pt
                end
                if r0 == 0 then
                    goto .done
                end

                t0 = mem64[stack + frame.k]
                t0 += 1
                mem64[stack + frame.k] = t0
                r0 = mem64[stack + frame.segs]
            end

            a0 := ctx
            invoke contour_close_cur
            r0 = 1
        .done:
        end
        ret
    end

// ============================================================================
// Edge Emission & Full Stroke Expansion (Width, Cap, Join, Miter, Dash)
// ============================================================================

// _edge_add_dev(ctx: *RenderCtx, x0_q16: i64, y0_q16: i64, x1_q16: i64, y1_q16: i64) -> ok: u64
// Converts device Q32.16 segment to Q8 subpixel edge, skips horizontal, updates edge bbox.
_edge_add_dev:
    do
        let ctx @ abi.arg0, px0 @ abi.arg1, y0 @ abi.arg2, px1 @ abi.arg3, y1 @ abi.arg4
        let cnt @ abi.arg5
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Convert Q16 -> Q8 with rounding (+128 >>> 8), clamped to i32 safe subpixel range [-2^24, +2^24]
        px0 += 128
        px0 >>>= 8
        y0 += 128
        y0 >>>= 8
        px1 += 128
        px1 >>>= 8
        y1 += 128
        y1 >>>= 8

        // Horizontal segments contribute zero vertical area
        if y0 == y1 then
            r0 = 1
            ret
        end

        // Clamp to [-16777216, +16777216] (i.e. +/- 65536 px) so i32 storage never wraps
        movi @t0, 16777216
        movi @t1, -16777216
        if px0 >s t0 then
            px0 := t0
        elseif px0 <s t1 then
            px0 := t1
        end
        if y0 >s t0 then
            y0 := t0
        elseif y0 <s t1 then
            y0 := t1
        end
        if px1 >s t0 then
            px1 := t0
        elseif px1 <s t1 then
            px1 := t1
        end
        if y1 >s t0 then
            y1 := t0
        elseif y1 <s t1 then
            y1 := t1
        end

        cnt:32 = mem32[ctx + RenderCtx.edges_count]
        t0:32 = mem32[ctx + RenderCtx.edges_cap]
        if cnt >=u t0 then
            r0 = 0
            ret
        end

        t1 := cnt
        t1 <<= 4                                // Edge.SIZE == 16
        t0 = mem64[ctx + RenderCtx.edges_ptr]
        t1 += t0
        mem32[t1 + Edge.x0] = px0:32
        mem32[t1 + Edge.y0] = y0:32
        mem32[t1 + Edge.x1] = px1:32
        mem32[t1 + Edge.y1] = y1:32

        cnt += 1
        mem32[ctx + RenderCtx.edges_count] = cnt:32

        // Update edge pixel bbox (min_x, min_y, max_x, max_y)
        t0 := px0
        if px1 <s t0 then
            t0 := px1
        end
        t0 >>>= 8
        t1:32 = mem32[ctx + RenderCtx.edge_min_x]
        t1 <<= 32
        t1 >>>= 32
        if t0 <s t1 then
            mem32[ctx + RenderCtx.edge_min_x] = t0:32
        end

        t0 := px0
        if px1 >s t0 then
            t0 := px1
        end
        t0 += 255
        t0 >>>= 8
        t1:32 = mem32[ctx + RenderCtx.edge_max_x]
        t1 <<= 32
        t1 >>>= 32
        if t0 >s t1 then
            mem32[ctx + RenderCtx.edge_max_x] = t0:32
        end

        t0 := y0
        if y1 <s t0 then
            t0 := y1
        end
        t0 >>>= 8
        t1:32 = mem32[ctx + RenderCtx.edge_min_y]
        t1 <<= 32
        t1 >>>= 32
        if t0 <s t1 then
            mem32[ctx + RenderCtx.edge_min_y] = t0:32
        end

        t0 := y0
        if y1 >s t0 then
            t0 := y1
        end
        t0 += 255
        t0 >>>= 8
        t1:32 = mem32[ctx + RenderCtx.edge_max_y]
        t1 <<= 32
        t1 >>>= 32
        if t0 >s t1 then
            mem32[ctx + RenderCtx.edge_max_y] = t0:32
        end

        r0 = 1
        ret
    end

// _emit_poly_dev(ctx: *RenderCtx, pts_local: *const VecPoint, count: u64) -> ok: u64
// Transforms closed local polygon (count <= 40) to device space, enforces positive signed area
// so overlapping stroke quads/joins/caps NEVER cancel each other under nonzero winding!
_emit_poly_dev:
    do
        let ctx_in @ abi.arg0, pts_in @ abi.arg1, cnt_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if cnt_in <u 3 then
            r0 = 1
            ret
        end

        // 40 * 16 B = 640 B stack buffer for transformed device points (well within AArch64 frame)
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(dpts: u8[640], area: i64), align 16
            let ctx @ abi.s0, src @ abi.s1, cnt @ abi.s2, dst @ abi.s3, idx @ abi.s4, nxt @ abi.s5
            ctx := ctx_in
            src := pts_in
            cnt := cnt_in
            if cnt >u 40 then
                cnt = 40
            end
            addr_stack @dst, frame.dpts

            // Transform all vertices local -> device via ctx.dev_ctm
            idx = 0
            while idx <u cnt do
                t0 := idx
                t0 <<= 4
                t0 += src
                a0 := ctx
                a0 += RenderCtx.dev_ctm
                a1 = mem64[t0 + VecPoint.x]
                a2 = mem64[t0 + VecPoint.y]
                invoke mat_apply
                t0 := idx
                t0 <<= 4
                t0 += dst
                mem64[t0 + VecPoint.x] = r0
                mem64[t0 + VecPoint.y] = r1
                idx += 1
            end

            // Compute signed shoelace area (shifted to Q8 to prevent overflow)
            t0 = 0
            mem64[stack + frame.area] = t0
            idx = 0
            while idx <u cnt do
                nxt := idx
                nxt += 1
                if nxt == cnt then
                    nxt = 0
                end
                t0 := idx
                t0 <<= 4
                t0 += dst
                t1 := nxt
                t1 <<= 4
                t1 += dst
                a0 = mem64[t0 + VecPoint.x]
                a0 >>>= 8
                a1 = mem64[t1 + VecPoint.y]
                a1 >>>= 8
                a0 *= a1

                a2 = mem64[t1 + VecPoint.x]
                a2 >>>= 8
                a3 = mem64[t0 + VecPoint.y]
                a3 >>>= 8
                a2 *= a3

                a0 -= a2
                t0 = mem64[stack + frame.area]
                t0 += a0
                mem64[stack + frame.area] = t0
                idx += 1
            end

            t0 = mem64[stack + frame.area]
            if t0 == 0 then
                r0 = 1
                goto .done
            end

            // Emit edges in positive orientation (forward if area > 0, reversed if area < 0)
            idx = 0
            while idx <u cnt do
                nxt := idx
                nxt += 1
                if nxt == cnt then
                    nxt = 0
                end
                t0 := idx
                t0 <<= 4
                t0 += dst
                t1 := nxt
                t1 <<= 4
                t1 += dst
                a0 = mem64[stack + frame.area]
                if a0 >s 0 then
                    a1 = mem64[t0 + VecPoint.x]
                    a2 = mem64[t0 + VecPoint.y]
                    a3 = mem64[t1 + VecPoint.x]
                    a4 = mem64[t1 + VecPoint.y]
                else
                    a1 = mem64[t1 + VecPoint.x]
                    a2 = mem64[t1 + VecPoint.y]
                    a3 = mem64[t0 + VecPoint.x]
                    a4 = mem64[t0 + VecPoint.y]
                end
                a0 := ctx
                invoke _edge_add_dev
                if r0 == 0 then
                    goto .done
                end
                idx += 1
            end
            r0 = 1
        .done:
        end
        ret
    end

// _emit_round_fan(ctx: *RenderCtx, cx: i64, cy: i64, a0_deg: i64, da_deg: i64, rad: i64) -> ok: u64
// Emits a circular wedge/disc polygon (for round joins, round caps, isolated round dots).
// If |da_deg| >= 360*65536, omits center vertex and emits full disc!
_emit_round_fan:
    do
        let ctx_in @ abi.arg0, cx_in @ abi.arg1, cy_in @ abi.arg2
        let a0_in @ abi.arg3, da_in @ abi.arg4, rad_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // 34 * 16 B = 544 B local polygon buffer
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(poly: u8[544], cx: i64, cy: i64, a0_v: i64, da_v: i64, rad: i64, steps: u64, full: u64), align 16
            let ctx @ abi.s0, pbuf @ abi.s1, cnt @ abi.s2, k @ abi.s3, ang @ abi.s4, px @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.cx] = cx_in
            mem64[stack + frame.cy] = cy_in
            mem64[stack + frame.a0_v] = a0_in
            mem64[stack + frame.da_v] = da_in
            mem64[stack + frame.rad] = rad_in

            addr_stack @pbuf, frame.poly
            cnt = 0

            // Check if full 360-degree disc
            t0 := da_in
            if t0 <s 0 then
                t0 = -t0
            end
            movi @t1, math.DEG_360_Q16
            if t0 >=u t1 then
                t1 = 1
                mem64[stack + frame.full] = t1
                t1 = 24
                mem64[stack + frame.steps] = t1
            else
                t1 = 0
                mem64[stack + frame.full] = t1
                // Center vertex first
                mem64[pbuf + VecPoint.x] = cx_in
                mem64[pbuf + VecPoint.y] = cy_in
                cnt = 1
                // steps = max(4, min(24, |da_deg| / 12 deg + 2))
                t0 >>= 16
                a0 := t0
                a1 = 12
                invoke math.divide_unsigned_64
                r0 += 2
                if r0 <u 4 then
                    r0 = 4
                end
                if r0 >u 24 then
                    r0 = 24
                end
                mem64[stack + frame.steps] = r0
            end

            k = 0
            t1 = mem64[stack + frame.steps]
            t0 = mem64[stack + frame.full]
            // Full disc: k = 0..steps-1; wedge: k = 0..steps
            while k <=u t1 do
                if t0 ~= 0 then
                    if k == t1 then
                        goto .emit
                    end
                end
                a0 = mem64[stack + frame.da_v]
                a0 *= k
                a1 := t1
                invoke math.divide_signed_64
                t0 = mem64[stack + frame.a0_v]
                ang := r0
                ang += t0

                a0 := ang
                invoke math.cosine_degrees_q16
                a0 := r0
                a1 = mem64[stack + frame.rad]
                invoke math.fixed_mul_q16
                px := r0
                t0 = mem64[stack + frame.cx]
                px += t0

                a0 := ang
                invoke math.sine_degrees_q16
                a0 := r0
                a1 = mem64[stack + frame.rad]
                invoke math.fixed_mul_q16
                t0 = mem64[stack + frame.cy]
                r0 += t0

                t0 := cnt
                t0 <<= 4
                t0 += pbuf
                mem64[t0 + VecPoint.x] = px
                mem64[t0 + VecPoint.y] = r0
                cnt += 1

                k += 1
                t1 = mem64[stack + frame.steps]
                t0 = mem64[stack + frame.full]
            end

        .emit:
            a0 := ctx
            a1 := pbuf
            a2 := cnt
            invoke _emit_poly_dev
        end
        ret
    end

// _stroke_contour_edges(ctx: *RenderCtx, pts_ptr: *const VecPoint, pt_count: u64, is_closed: u64) -> ok: u64
// Expands a single local contour into segment quads + joins (miter/round/bevel) + caps (butt/round/square).
_stroke_contour_edges:
    do
        let ctx_in @ abi.arg0, pts_in @ abi.arg1, cnt_in @ abi.arg2, closed_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if cnt_in == 0 then
            r0 = 1
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(quad: u8[64], st: u64, pts: u64, cnt: u64, closed: u64, hw: i64, miter_lim: i64, cap_m: u64, join_m: u64, n_segs: u64, seg_i: u64, p0x: i64, p0y: i64, p1x: i64, p1y: i64, ux: i64, uy: i64, nx: i64, ny: i64, prev_ux: i64, prev_uy: i64, first_ux: i64, first_uy: i64, has_prev: u64, first_x: i64, first_y: i64, last_x: i64, last_y: i64, ang0: i64, ang1: i64), align 16
            let ctx @ abi.s0, dx_r @ abi.s1, dy @ abi.s2, len @ abi.s3, vx @ abi.s4, vy @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.pts] = pts_in
            mem64[stack + frame.cnt] = cnt_in
            mem64[stack + frame.closed] = closed_in

            // Fetch active DrawState
            t0:32 = mem32[ctx + RenderCtx.state_top]
            movi @t1, DrawState.SIZE
            t0 *= t1
            t1 = mem64[ctx + RenderCtx.states_ptr]
            t1 += t0
            mem64[stack + frame.st] = t1

            t0 = mem64[t1 + DrawState.width_q16]
            t0 >>>= 1                           // half_width
            if t0 == 0 then
                t0 = 1
            end
            mem64[stack + frame.hw] = t0
            t0 = mem64[t1 + DrawState.miter_q16]
            mem64[stack + frame.miter_lim] = t0
            t0:32 = mem32[t1 + DrawState.cap]
            mem64[stack + frame.cap_m] = t0
            t0:32 = mem32[t1 + DrawState.join]
            mem64[stack + frame.join_m] = t0

            // Number of candidate segments: cnt if closed (and cnt >= 2), else cnt - 1
            t0 = cnt_in
            if closed_in == 0 then
                if t0 ~= 0 then
                    t0 -= 1
                end
            else
                if t0 <u 2 then
                    t0 = 0
                end
            end
            mem64[stack + frame.n_segs] = t0

            t0 = 0
            mem64[stack + frame.has_prev] = t0
            mem64[stack + frame.seg_i] = t0
            t1 = mem64[stack + frame.n_segs]
            while t0 <u t1 do
                // Load segment endpoints P0 = pts[seg_i], P1 = pts[(seg_i + 1) % cnt]
                t1 := t0
                t1 <<= 4
                a0 = mem64[stack + frame.pts]
                t1 += a0
                a1 = mem64[t1 + VecPoint.x]
                mem64[stack + frame.p0x] = a1
                a1 = mem64[t1 + VecPoint.y]
                mem64[stack + frame.p0y] = a1

                t1 := t0
                t1 += 1
                a2 = mem64[stack + frame.cnt]
                if t1 >=u a2 then
                    t1 = 0
                end
                t1 <<= 4
                t1 += a0
                a1 = mem64[t1 + VecPoint.x]
                mem64[stack + frame.p1x] = a1
                a1 = mem64[t1 + VecPoint.y]
                mem64[stack + frame.p1y] = a1

                dx_r = mem64[stack + frame.p1x]
                t1 = mem64[stack + frame.p0x]
                dx_r -= t1
                dy = mem64[stack + frame.p1y]
                t1 = mem64[stack + frame.p0y]
                dy -= t1

                // Skip zero-length segment
                if dx_r == 0 then
                    if dy == 0 then
                        goto .next_seg
                    end
                end

                // Compute unit direction (ux, uy) in Q16 safely (shift down if |dx|,|dy| > 2^28)
                vx := dx_r
                vy := dy
                t0 := vx
                if t0 <s 0 then
                    t0 = -t0
                end
                t1 := vy
                if t1 <s 0 then
                    t1 = -t1
                end
                if t1 >u t0 then
                    t0 := t1
                end
                movi @t1, 0x10000000
                while t0 >u t1 do
                    t0 >>= 1
                    vx >>>= 1
                    vy >>>= 1
                end
                a0 := vx
                a0 *= vx
                t1 := vy
                t1 *= vy
                a0 += t1
                invoke math.isqrt_64
                len := r0
                if len == 0 then
                    goto .next_seg
                end

                a0 := vx
                a1 := len
                invoke math.fixed_div_q16
                mem64[stack + frame.ux] = r0

                a0 := vy
                a1 := len
                invoke math.fixed_div_q16
                mem64[stack + frame.uy] = r0

                // Half-width left normal: (nx, ny) = (-uy * hw, ux * hw)
                a0 = mem64[stack + frame.uy]
                a0 = -a0
                a1 = mem64[stack + frame.hw]
                invoke math.fixed_mul_q16
                mem64[stack + frame.nx] = r0

                a0 = mem64[stack + frame.ux]
                a1 = mem64[stack + frame.hw]
                invoke math.fixed_mul_q16
                mem64[stack + frame.ny] = r0

                // Build segment quad: (P0 + N, P1 + N, P1 - N, P0 - N)
                addr_stack @a1, frame.quad
                vx = mem64[stack + frame.p0x]
                vy = mem64[stack + frame.p0y]
                dx_r = mem64[stack + frame.nx]
                dy = mem64[stack + frame.ny]

                t0 := vx
                t0 += dx_r
                mem64[a1 + 0 + VecPoint.x] = t0
                t0 := vy
                t0 += dy
                mem64[a1 + 0 + VecPoint.y] = t0

                t0 := vx
                t0 -= dx_r
                mem64[a1 + 48 + VecPoint.x] = t0
                t0 := vy
                t0 -= dy
                mem64[a1 + 48 + VecPoint.y] = t0

                vx = mem64[stack + frame.p1x]
                vy = mem64[stack + frame.p1y]
                t0 := vx
                t0 += dx_r
                mem64[a1 + 16 + VecPoint.x] = t0
                t0 := vy
                t0 += dy
                mem64[a1 + 16 + VecPoint.y] = t0

                t0 := vx
                t0 -= dx_r
                mem64[a1 + 32 + VecPoint.x] = t0
                t0 := vy
                t0 -= dy
                mem64[a1 + 32 + VecPoint.y] = t0

                a0 := ctx
                a2 = 4
                invoke _emit_poly_dev
                if r0 == 0 then
                    goto .done
                end

                // Save first segment or emit join at P0 between prev_u and cur_u
                t0 = mem64[stack + frame.has_prev]
                if t0 == 0 then
                    t0 = 1
                    mem64[stack + frame.has_prev] = t0
                    t0 = mem64[stack + frame.ux]
                    mem64[stack + frame.first_ux] = t0
                    t0 = mem64[stack + frame.uy]
                    mem64[stack + frame.first_uy] = t0
                    t0 = mem64[stack + frame.p0x]
                    mem64[stack + frame.first_x] = t0
                    t0 = mem64[stack + frame.p0y]
                    mem64[stack + frame.first_y] = t0
                else
                    // Emit join at (p0x, p0y) between (prev_ux, prev_uy) and (ux, uy)
                    // cross = prev_ux * uy - prev_uy * ux
                    a0 = mem64[stack + frame.prev_ux]
                    a1 = mem64[stack + frame.uy]
                    invoke math.fixed_mul_q16
                    dx_r := r0
                    a0 = mem64[stack + frame.prev_uy]
                    a1 = mem64[stack + frame.ux]
                    invoke math.fixed_mul_q16
                    dx_r -= r0                    // cross in Q16

                    if dx_r ~= 0 then
                        // Outer normal sign s = -1 if cross > 0 (right side), +1 if cross < 0 (left side)
                        // n0_unit = (-prev_uy, prev_ux) * s, n1_unit = (-uy, ux) * s
                        if dx_r >s 0 then
                            vx = mem64[stack + frame.prev_uy]
                            vy = mem64[stack + frame.prev_ux]
                            vy = -vy
                            dx_r = mem64[stack + frame.uy]
                            dy = mem64[stack + frame.ux]
                            dy = -dy
                        else
                            vx = mem64[stack + frame.prev_uy]
                            vx = -vx
                            vy = mem64[stack + frame.prev_ux]
                            dx_r = mem64[stack + frame.uy]
                            dx_r = -dx_r
                            dy = mem64[stack + frame.ux]
                        end

                        t0 = mem64[stack + frame.join_m]
                        if t0 == JOIN_ROUND then
                            a0 := vy
                            a1 := vx
                            invoke math.atan2_degrees_q16
                            mem64[stack + frame.ang0] = r0
                            a0 := dy
                            a1 := dx_r
                            invoke math.atan2_degrees_q16
                            t0 = mem64[stack + frame.ang0]
                            r0 -= t0
                            // Shortest signed angle in (-180, +180]
                            a4 := r0
                            movi @t1, math.DEG_180_Q16
                            movi @t0, math.DEG_360_Q16
                            if a4 >s t1 then
                                a4 -= t0
                            end
                            t1 = -t1
                            if a4 <s t1 then
                                a4 += t0
                            end
                            a0 := ctx
                            a1 = mem64[stack + frame.p0x]
                            a2 = mem64[stack + frame.p0y]
                            a3 = mem64[stack + frame.ang0]
                            a5 = mem64[stack + frame.hw]
                            invoke _emit_round_fan
                            if r0 == 0 then
                                goto .done
                            end
                        else
                            // Compute P_out0 = P0 + hw * n0, P_out1 = P0 + hw * n1 in quad[1], quad[2]
                            addr_stack @a2, frame.quad
                            t0 = mem64[stack + frame.p0x]
                            mem64[a2 + 0 + VecPoint.x] = t0
                            t0 = mem64[stack + frame.p0y]
                            mem64[a2 + 0 + VecPoint.y] = t0

                            a0 := vx
                            a1 = mem64[stack + frame.hw]
                            invoke math.fixed_mul_q16
                            t0 = mem64[stack + frame.p0x]
                            r0 += t0
                            addr_stack @a2, frame.quad
                            mem64[a2 + 16 + VecPoint.x] = r0

                            a0 := vy
                            a1 = mem64[stack + frame.hw]
                            invoke math.fixed_mul_q16
                            t0 = mem64[stack + frame.p0y]
                            r0 += t0
                            addr_stack @a2, frame.quad
                            mem64[a2 + 16 + VecPoint.y] = r0

                            a0 := dx_r
                            a1 = mem64[stack + frame.hw]
                            invoke math.fixed_mul_q16
                            t0 = mem64[stack + frame.p0x]
                            r0 += t0
                            addr_stack @a2, frame.quad
                            mem64[a2 + 32 + VecPoint.x] = r0

                            a0 := dy
                            a1 = mem64[stack + frame.hw]
                            invoke math.fixed_mul_q16
                            t0 = mem64[stack + frame.p0y]
                            r0 += t0
                            addr_stack @a2, frame.quad
                            mem64[a2 + 32 + VecPoint.y] = r0

                            t0 = mem64[stack + frame.join_m]
                            if t0 == JOIN_MITER then
                                // m = n0 + n1 (in Q16), m_len2 = (mx^2 + my^2) in Q16
                                vx += dx_r        // mx
                                vy += dy        // my
                                a0 := vx
                                a1 := vx
                                invoke math.fixed_mul_q16
                                len := r0
                                a0 := vy
                                a1 := vy
                                invoke math.fixed_mul_q16
                                len += r0       // m_len2 in Q16 (in [0, 4*65536])

                                // Check 4 <= miter_lim^2 * m_len2 -> miter_lim^2 in Q16
                                a0 = mem64[stack + frame.miter_lim]
                                a1 := a0
                                invoke math.fixed_mul_q16
                                if r1 == 0 then
                                    a0 := r0
                                    a1 := len
                                    invoke math.fixed_mul_q16
                                    movi @t0, 4 * math.FIXED_ONE
                                    if r1 ~= 0 then
                                        goto .do_miter
                                    end
                                    if r0 >=u t0 then
                                        goto .do_miter
                                    end
                                end
                                // Miter exceeded -> fallback to bevel triangle!
                                goto .do_bevel

                            .do_miter:
                                // M = P0 + m * (2 * hw / m_len2)
                                if len == 0 then
                                    goto .do_bevel
                                end
                                a0 = mem64[stack + frame.hw]
                                a0 <<= 1
                                a1 := len
                                invoke math.fixed_div_q16
                                if r1 ~= 0 then
                                    goto .do_bevel
                                end
                                len := r0       // scale_m

                                // Shift quad[2] -> quad[3], place miter tip M at quad[2]
                                addr_stack @a2, frame.quad
                                t0 = mem64[a2 + 32 + VecPoint.x]
                                mem64[a2 + 48 + VecPoint.x] = t0
                                t0 = mem64[a2 + 32 + VecPoint.y]
                                mem64[a2 + 48 + VecPoint.y] = t0

                                a0 := vx
                                a1 := len
                                invoke math.fixed_mul_q16
                                t0 = mem64[stack + frame.p0x]
                                r0 += t0
                                addr_stack @a2, frame.quad
                                mem64[a2 + 32 + VecPoint.x] = r0

                                a0 := vy
                                a1 := len
                                invoke math.fixed_mul_q16
                                t0 = mem64[stack + frame.p0y]
                                r0 += t0
                                addr_stack @a2, frame.quad
                                mem64[a2 + 32 + VecPoint.y] = r0

                                a0 := ctx
                                addr_stack @a1, frame.quad
                                a2 = 4
                                invoke _emit_poly_dev
                                if r0 == 0 then
                                    goto .done
                                end
                                goto .join_done
                            end

                        .do_bevel:
                            a0 := ctx
                            addr_stack @a1, frame.quad
                            a2 = 3
                            invoke _emit_poly_dev
                            if r0 == 0 then
                                goto .done
                            end
                        .join_done:
                        end
                    end
                end

                // Update prev_u & last point
                t0 = mem64[stack + frame.ux]
                mem64[stack + frame.prev_ux] = t0
                t0 = mem64[stack + frame.uy]
                mem64[stack + frame.prev_uy] = t0
                t0 = mem64[stack + frame.p1x]
                mem64[stack + frame.last_x] = t0
                t0 = mem64[stack + frame.p1y]
                mem64[stack + frame.last_y] = t0

            .next_seg:
                t0 = mem64[stack + frame.seg_i]
                t0 += 1
                mem64[stack + frame.seg_i] = t0
                t1 = mem64[stack + frame.n_segs]
            end

            // Check isolated zero-length open contour (Spec 13 §6)
            t0 = mem64[stack + frame.has_prev]
            if t0 == 0 then
                t1 = mem64[stack + frame.closed]
                if t1 == 0 then
                    t0 = mem64[stack + frame.cap_m]
                    a0 = mem64[stack + frame.pts]
                    vx = mem64[a0 + VecPoint.x]
                    vy = mem64[a0 + VecPoint.y]
                    dx_r = mem64[stack + frame.hw]
                    if t0 == CAP_ROUND then
                        a0 := ctx
                        a1 := vx
                        a2 := vy
                        a3 = 0
                        movi @a4, math.DEG_360_Q16
                        a5 := dx_r
                        invoke _emit_round_fan
                        goto .done
                    elseif t0 == CAP_SQUARE then
                        addr_stack @a1, frame.quad
                        t0 := vx
                        t0 -= dx_r
                        mem64[a1 + 0 + VecPoint.x] = t0
                        mem64[a1 + 48 + VecPoint.x] = t0
                        t0 := vx
                        t0 += dx_r
                        mem64[a1 + 16 + VecPoint.x] = t0
                        mem64[a1 + 32 + VecPoint.x] = t0
                        t0 := vy
                        t0 -= dx_r
                        mem64[a1 + 0 + VecPoint.y] = t0
                        mem64[a1 + 16 + VecPoint.y] = t0
                        t0 := vy
                        t0 += dx_r
                        mem64[a1 + 32 + VecPoint.y] = t0
                        mem64[a1 + 48 + VecPoint.y] = t0
                        a0 := ctx
                        a2 = 4
                        invoke _emit_poly_dev
                        goto .done
                    end
                end
                r0 = 1
                goto .done
            end

            // If closed: emit closing join at (first_x, first_y) between prev_u and first_u!
            // If open: emit start cap at (first_x, first_y, -first_u) and end cap at (last_x, last_y, +prev_u)!
            t0 = mem64[stack + frame.closed]
            if t0 ~= 0 then
                // Closing join at (first_x, first_y)
                a0 = mem64[stack + frame.prev_ux]
                a1 = mem64[stack + frame.first_uy]
                invoke math.fixed_mul_q16
                dx_r := r0
                a0 = mem64[stack + frame.prev_uy]
                a1 = mem64[stack + frame.first_ux]
                invoke math.fixed_mul_q16
                dx_r -= r0

                if dx_r ~= 0 then
                    if dx_r >s 0 then
                        vx = mem64[stack + frame.prev_uy]
                        vy = mem64[stack + frame.prev_ux]
                        vy = -vy
                        dx_r = mem64[stack + frame.first_uy]
                        dy = mem64[stack + frame.first_ux]
                        dy = -dy
                    else
                        vx = mem64[stack + frame.prev_uy]
                        vx = -vx
                        vy = mem64[stack + frame.prev_ux]
                        dx_r = mem64[stack + frame.first_uy]
                        dx_r = -dx_r
                        dy = mem64[stack + frame.first_ux]
                    end

                    t0 = mem64[stack + frame.join_m]
                    if t0 == JOIN_ROUND then
                        a0 := vy
                        a1 := vx
                        invoke math.atan2_degrees_q16
                        mem64[stack + frame.ang0] = r0
                        a0 := dy
                        a1 := dx_r
                        invoke math.atan2_degrees_q16
                        t0 = mem64[stack + frame.ang0]
                        r0 -= t0
                        a4 := r0
                        movi @t1, math.DEG_180_Q16
                        movi @t0, math.DEG_360_Q16
                        if a4 >s t1 then
                            a4 -= t0
                        end
                        t1 = -t1
                        if a4 <s t1 then
                            a4 += t0
                        end
                        a0 := ctx
                        a1 = mem64[stack + frame.first_x]
                        a2 = mem64[stack + frame.first_y]
                        a3 = mem64[stack + frame.ang0]
                        a5 = mem64[stack + frame.hw]
                        invoke _emit_round_fan
                        goto .done
                    else
                        addr_stack @a2, frame.quad
                        t0 = mem64[stack + frame.first_x]
                        mem64[a2 + 0 + VecPoint.x] = t0
                        t0 = mem64[stack + frame.first_y]
                        mem64[a2 + 0 + VecPoint.y] = t0

                        a0 := vx
                        a1 = mem64[stack + frame.hw]
                        invoke math.fixed_mul_q16
                        t0 = mem64[stack + frame.first_x]
                        r0 += t0
                        addr_stack @a2, frame.quad
                        mem64[a2 + 16 + VecPoint.x] = r0

                        a0 := vy
                        a1 = mem64[stack + frame.hw]
                        invoke math.fixed_mul_q16
                        t0 = mem64[stack + frame.first_y]
                        r0 += t0
                        addr_stack @a2, frame.quad
                        mem64[a2 + 16 + VecPoint.y] = r0

                        a0 := dx_r
                        a1 = mem64[stack + frame.hw]
                        invoke math.fixed_mul_q16
                        t0 = mem64[stack + frame.first_x]
                        r0 += t0
                        addr_stack @a2, frame.quad
                        mem64[a2 + 32 + VecPoint.x] = r0

                        a0 := dy
                        a1 = mem64[stack + frame.hw]
                        invoke math.fixed_mul_q16
                        t0 = mem64[stack + frame.first_y]
                        r0 += t0
                        addr_stack @a2, frame.quad
                        mem64[a2 + 32 + VecPoint.y] = r0

                        t0 = mem64[stack + frame.join_m]
                        if t0 == JOIN_MITER then
                            vx += dx_r
                            vy += dy
                            a0 := vx
                            a1 := vx
                            invoke math.fixed_mul_q16
                            len := r0
                            a0 := vy
                            a1 := vy
                            invoke math.fixed_mul_q16
                            len += r0

                            a0 = mem64[stack + frame.miter_lim]
                            a1 := a0
                            invoke math.fixed_mul_q16
                            if r1 == 0 then
                                a0 := r0
                                a1 := len
                                invoke math.fixed_mul_q16
                                movi @t0, 4 * math.FIXED_ONE
                                if r1 ~= 0 then
                                    goto .cl_miter
                                end
                                if r0 >=u t0 then
                                    goto .cl_miter
                                end
                            end
                            goto .cl_bevel

                        .cl_miter:
                            if len == 0 then
                                goto .cl_bevel
                            end
                            a0 = mem64[stack + frame.hw]
                            a0 <<= 1
                            a1 := len
                            invoke math.fixed_div_q16
                            if r1 ~= 0 then
                                goto .cl_bevel
                            end
                            len := r0

                            addr_stack @a2, frame.quad
                            t0 = mem64[a2 + 32 + VecPoint.x]
                            mem64[a2 + 48 + VecPoint.x] = t0
                            t0 = mem64[a2 + 32 + VecPoint.y]
                            mem64[a2 + 48 + VecPoint.y] = t0

                            a0 := vx
                            a1 := len
                            invoke math.fixed_mul_q16
                            t0 = mem64[stack + frame.first_x]
                            r0 += t0
                            addr_stack @a2, frame.quad
                            mem64[a2 + 32 + VecPoint.x] = r0

                            a0 := vy
                            a1 := len
                            invoke math.fixed_mul_q16
                            t0 = mem64[stack + frame.first_y]
                            r0 += t0
                            addr_stack @a2, frame.quad
                            mem64[a2 + 32 + VecPoint.y] = r0

                            a0 := ctx
                            addr_stack @a1, frame.quad
                            a2 = 4
                            invoke _emit_poly_dev
                            goto .done
                        end
                    .cl_bevel:
                        a0 := ctx
                        addr_stack @a1, frame.quad
                        a2 = 3
                        invoke _emit_poly_dev
                        goto .done
                    end
                end
            else
                // Open contour caps: CAP_ROUND or CAP_SQUARE (CAP_BUTT needs nothing)
                t0 = mem64[stack + frame.cap_m]
                if t0 == CAP_ROUND then
                    // Start cap: semicircle around (first_x, first_y) facing -first_u
                    a0 = mem64[stack + frame.first_ux]
                    a1 = mem64[stack + frame.first_uy]
                    a1 = -a1
                    // Normal pointing left: (-first_uy, first_ux) -> start angle = atan2(first_ux, -first_uy)
                    invoke math.atan2_degrees_q16
                    a3 := r0
                    a0 := ctx
                    a1 = mem64[stack + frame.first_x]
                    a2 = mem64[stack + frame.first_y]
                    movi @a4, math.DEG_180_Q16
                    a5 = mem64[stack + frame.hw]
                    invoke _emit_round_fan
                    if r0 == 0 then
                        goto .done
                    end

                    // End cap: semicircle around (last_x, last_y) facing +prev_u
                    a0 = mem64[stack + frame.prev_ux]
                    a0 = -a0
                    a1 = mem64[stack + frame.prev_uy]
                    invoke math.atan2_degrees_q16
                    a3 := r0
                    a0 := ctx
                    a1 = mem64[stack + frame.last_x]
                    a2 = mem64[stack + frame.last_y]
                    movi @a4, math.DEG_180_Q16
                    a5 = mem64[stack + frame.hw]
                    invoke _emit_round_fan
                    goto .done
                elseif t0 == CAP_SQUARE then
                    // Start square cap: extend by (-first_u * hw)
                    a0 = mem64[stack + frame.first_ux]
                    a1 = mem64[stack + frame.hw]
                    invoke math.fixed_mul_q16
                    dx_r := r0                    // ux * hw
                    a0 = mem64[stack + frame.first_uy]
                    a1 = mem64[stack + frame.hw]
                    invoke math.fixed_mul_q16
                    dy := r0                    // uy * hw (note normal = (-dy, dx))

                    vx = mem64[stack + frame.first_x]
                    vy = mem64[stack + frame.first_y]
                    addr_stack @a1, frame.quad
                    // q0 = P + N = (vx - dy, vy + dx)
                    t0 := vx
                    t0 -= dy
                    mem64[a1 + 0 + VecPoint.x] = t0
                    t0 := vy
                    t0 += dx_r
                    mem64[a1 + 0 + VecPoint.y] = t0
                    // q1 = P - N = (vx + dy, vy - dx)
                    t0 := vx
                    t0 += dy
                    mem64[a1 + 16 + VecPoint.x] = t0
                    t0 := vy
                    t0 -= dx_r
                    mem64[a1 + 16 + VecPoint.y] = t0
                    // q2 = P - U - N = (vx - dx + dy, vy - dy - dx)
                    t0 := vx
                    t0 -= dx_r
                    t0 += dy
                    mem64[a1 + 32 + VecPoint.x] = t0
                    t0 := vy
                    t0 -= dy
                    t0 -= dx_r
                    mem64[a1 + 32 + VecPoint.y] = t0
                    // q3 = P - U + N = (vx - dx - dy, vy - dy + dx)
                    t0 := vx
                    t0 -= dx_r
                    t0 -= dy
                    mem64[a1 + 48 + VecPoint.x] = t0
                    t0 := vy
                    t0 -= dy
                    t0 += dx_r
                    mem64[a1 + 48 + VecPoint.y] = t0
                    a0 := ctx
                    a2 = 4
                    invoke _emit_poly_dev
                    if r0 == 0 then
                        goto .done
                    end

                    // End square cap: extend by (+prev_u * hw)
                    a0 = mem64[stack + frame.prev_ux]
                    a1 = mem64[stack + frame.hw]
                    invoke math.fixed_mul_q16
                    dx_r := r0
                    a0 = mem64[stack + frame.prev_uy]
                    a1 = mem64[stack + frame.hw]
                    invoke math.fixed_mul_q16
                    dy := r0

                    vx = mem64[stack + frame.last_x]
                    vy = mem64[stack + frame.last_y]
                    addr_stack @a1, frame.quad
                    t0 := vx
                    t0 -= dy
                    mem64[a1 + 0 + VecPoint.x] = t0
                    t0 := vy
                    t0 += dx_r
                    mem64[a1 + 0 + VecPoint.y] = t0

                    t0 := vx
                    t0 += dx_r
                    t0 -= dy
                    mem64[a1 + 16 + VecPoint.x] = t0
                    t0 := vy
                    t0 += dy
                    t0 += dx_r
                    mem64[a1 + 16 + VecPoint.y] = t0

                    t0 := vx
                    t0 += dx_r
                    t0 += dy
                    mem64[a1 + 32 + VecPoint.x] = t0
                    t0 := vy
                    t0 += dy
                    t0 -= dx_r
                    mem64[a1 + 32 + VecPoint.y] = t0

                    t0 := vx
                    t0 += dy
                    mem64[a1 + 48 + VecPoint.x] = t0
                    t0 := vy
                    t0 -= dx_r
                    mem64[a1 + 48 + VecPoint.y] = t0

                    a0 := ctx
                    a2 = 4
                    invoke _emit_poly_dev
                    goto .done
                end
            end

            r0 = 1
        .done:
        end
        ret
    end

// _dash_and_stroke_contour(ctx: *RenderCtx, pts_ptr: *const VecPoint, pt_count: u64, is_closed: u64) -> ok: u64
// Applies Spec 13 §6 dash pattern (restarting per contour, offset wrapped modulo sum) then strokes.
_dash_and_stroke_contour:
    do
        let ctx_in @ abi.arg0, pts_in @ abi.arg1, cnt_in @ abi.arg2, closed_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Check if dashing is active
        t0:32 = mem32[ctx_in + RenderCtx.state_top]
        movi @t1, DrawState.SIZE
        t0 *= t1
        t1 = mem64[ctx_in + RenderCtx.states_ptr]
        t1 += t0
        t0:32 = mem32[t1 + DrawState.dash_count]
        if t0 == 0 then
            tail_invoke _stroke_contour_edges
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(st: u64, pts: u64, cnt: u64, closed: u64, d_cnt: u64, d_sum: i64, d_idx: u64, d_rem: i64, seg_i: u64, n_segs: u64, cur_x: i64, cur_y: i64, p1x: i64, p1y: i64, seg_rem: i64, sub_buf: u64, sub_cnt: u64, sub_cap: u64, mark: u64), align 16
            let ctx @ abi.s0, dx_r @ abi.s1, dy @ abi.s2, slen @ abi.s3, step @ abi.s4, nx @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.st] = t1
            mem64[stack + frame.pts] = pts_in
            mem64[stack + frame.cnt] = cnt_in
            mem64[stack + frame.closed] = closed_in
            mem64[stack + frame.d_cnt] = t0

            if cnt_in <u 2 then
                a0 := ctx
                a1 := pts_in
                a2 := cnt_in
                a3 := closed_in
                invoke _stroke_contour_edges
                goto .done
            end

            // Compute dash sum
            dx_r = 0
            dy = 0
            a1 := t1
            a1 += DrawState.dash_arr
            while dy <u t0 do
                a0 = mem64[a1 + dy * 8]
                dx_r += a0
                dy += 1
            end
            if dx_r <=s 0 then
                a0 := ctx
                a1 = mem64[stack + frame.pts]
                a2 = mem64[stack + frame.cnt]
                a3 = mem64[stack + frame.closed]
                invoke _stroke_contour_edges
                goto .done
            end
            mem64[stack + frame.d_sum] = dx_r

            // Wrap dash_offset modulo d_sum into [0, d_sum)
            a0 = mem64[t1 + DrawState.dash_offset]
            a1 := dx_r
            invoke math.divide_signed_64
            r0 *= dx_r
            t1 = mem64[stack + frame.st]
            dy = mem64[t1 + DrawState.dash_offset]
            dy -= r0
            if dy <s 0 then
                dy += dx_r
            end
            if dy >=s dx_r then
                dy -= dx_r
            end

            // Advance (d_idx, d_rem) by wrapped offset dy
            dx_r = 0
            a2 := t1
            a2 += DrawState.dash_arr
            a0 = mem64[a2]
            while dy >=s a0 do
                dy -= a0
                dx_r += 1
                a1 = mem64[stack + frame.d_cnt]
                if dx_r >=u a1 then
                    dx_r = 0
                end
                a0 = mem64[a2 + dx_r * 8]
            end
            a0 -= dy
            mem64[stack + frame.d_idx] = dx_r
            mem64[stack + frame.d_rem] = a0

            // Allocate temp sub-polyline buffer in arena (up to cnt + 64 points)
            t0 = mem64[ctx + RenderCtx.arena_pos]
            mem64[stack + frame.mark] = t0
            t0 = mem64[stack + frame.cnt]
            t0 += 64
            mem64[stack + frame.sub_cap] = t0
            a0 := ctx
            a1 := t0
            a1 <<= 4
            invoke arena_alloc
            if r0 == 0 then
                goto .done
            end
            mem64[stack + frame.sub_buf] = r0
            t0 = 0
            mem64[stack + frame.sub_cnt] = t0

            // Number of segments
            t0 = mem64[stack + frame.cnt]
            t1 = mem64[stack + frame.closed]
            if t1 == 0 then
                t0 -= 1
            end
            mem64[stack + frame.n_segs] = t0
            t0 = 0
            mem64[stack + frame.seg_i] = t0

            // If starting in an "on" dash (even d_idx), seed sub_buf[0] = pts[0]
            t0 = mem64[stack + frame.d_idx]
            t0 &= 1
            if t0 == 0 then
                a0 = mem64[stack + frame.pts]
                a1 = mem64[stack + frame.sub_buf]
                t0 = mem64[a0 + VecPoint.x]
                mem64[a1 + VecPoint.x] = t0
                t0 = mem64[a0 + VecPoint.y]
                mem64[a1 + VecPoint.y] = t0
                t0 = 1
                mem64[stack + frame.sub_cnt] = t0
            end

            t0 = mem64[stack + frame.seg_i]
            t1 = mem64[stack + frame.n_segs]
            while t0 <u t1 do
                a0 = mem64[stack + frame.pts]
                t1 := t0
                t1 <<= 4
                t1 += a0
                a1 = mem64[t1 + VecPoint.x]
                mem64[stack + frame.cur_x] = a1
                a1 = mem64[t1 + VecPoint.y]
                mem64[stack + frame.cur_y] = a1

                t1 := t0
                t1 += 1
                a2 = mem64[stack + frame.cnt]
                if t1 >=u a2 then
                    t1 = 0
                end
                t1 <<= 4
                t1 += a0
                a1 = mem64[t1 + VecPoint.x]
                mem64[stack + frame.p1x] = a1
                a1 = mem64[t1 + VecPoint.y]
                mem64[stack + frame.p1y] = a1

                dx_r = mem64[stack + frame.p1x]
                t1 = mem64[stack + frame.cur_x]
                dx_r -= t1
                dy = mem64[stack + frame.p1y]
                t1 = mem64[stack + frame.cur_y]
                dy -= t1

                // Compute segment length in Q16
                t0 := dx_r
                if t0 <s 0 then
                    t0 = -t0
                end
                t1 := dy
                if t1 <s 0 then
                    t1 = -t1
                end
                if t1 >u t0 then
                    t0 := t1
                end
                if t0 == 0 then
                    goto .next_dseg
                end

                // Scale down if > 2^28 for isqrt_64
                step = 0
                a0 := dx_r
                a1 := dy
                movi @t1, 0x10000000
                while t0 >u t1 do
                    t0 >>= 1
                    a0 >>>= 1
                    a1 >>>= 1
                    step += 1
                end
                a0 *= a0
                a1 *= a1
                a0 += a1
                invoke math.isqrt_64
                if step ~= 0 then
                    if_arch aarch64
                        lsl @r0, @r0, @step
                    elseif_arch x86_64
                        mov rcx, @step
                        shl @r0, cl
                    end
                end
                slen := r0
                if slen == 0 then
                    goto .next_dseg
                end
                mem64[stack + frame.seg_rem] = slen

                // Consume seg_rem against dash intervals
                while slen >s 0 do
                    step = mem64[stack + frame.d_rem]
                    if step >s slen then
                        step := slen
                    end

                    // Advance (cur_x, cur_y) by step/slen toward (p1x, p1y)
                    if step == slen then
                        nx = mem64[stack + frame.p1x]
                        t0 = mem64[stack + frame.p1y]
                    else
                        a0 = mem64[stack + frame.p1x]
                        t1 = mem64[stack + frame.cur_x]
                        a0 -= t1
                        a1 := step
                        invoke math.fixed_mul_q16
                        a0 := r0
                        a1 := slen
                        invoke math.fixed_div_q16
                        t1 = mem64[stack + frame.cur_x]
                        nx := t1
                        nx += r0

                        a0 = mem64[stack + frame.p1y]
                        t1 = mem64[stack + frame.cur_y]
                        a0 -= t1
                        a1 := step
                        invoke math.fixed_mul_q16
                        a0 := r0
                        a1 := slen
                        invoke math.fixed_div_q16
                        t1 = mem64[stack + frame.cur_y]
                        t0 := t1
                        t0 += r0
                    end
                    mem64[stack + frame.cur_x] = nx
                    mem64[stack + frame.cur_y] = t0

                    // If "on" (even d_idx), append (nx, cur_y) to sub_buf
                    t1 = mem64[stack + frame.d_idx]
                    t1 &= 1
                    if t1 == 0 then
                        a0 = mem64[stack + frame.sub_cnt]
                        a1 = mem64[stack + frame.sub_cap]
                        if a0 <u a1 then
                            a2 = mem64[stack + frame.sub_buf]
                            a1 := a0
                            a1 <<= 4
                            a2 += a1
                            mem64[a2 + VecPoint.x] = nx
                            mem64[a2 + VecPoint.y] = t0
                            a0 += 1
                            mem64[stack + frame.sub_cnt] = a0
                        end
                    end

                    slen -= step
                    t0 = mem64[stack + frame.d_rem]
                    t0 -= step
                    mem64[stack + frame.d_rem] = t0
                    if t0 <=s 0 then
                        // Transition dash state!
                        t1 = mem64[stack + frame.d_idx]
                        a0 := t1
                        a0 &= 1
                        if a0 == 0 then
                            // Ending an "on" dash -> flush sub_buf!
                            a2 = mem64[stack + frame.sub_cnt]
                            if a2 >=u 1 then
                                a0 := ctx
                                a1 = mem64[stack + frame.sub_buf]
                                a3 = 0          // open dashed segment
                                invoke _stroke_contour_edges
                                if r0 == 0 then
                                    goto .restore
                                end
                            end
                            t0 = 0
                            mem64[stack + frame.sub_cnt] = t0
                        end

                        t1 = mem64[stack + frame.d_idx]
                        t1 += 1
                        a0 = mem64[stack + frame.d_cnt]
                        if t1 >=u a0 then
                            t1 = 0
                        end
                        mem64[stack + frame.d_idx] = t1
                        a1 = mem64[stack + frame.st]
                        a1 += DrawState.dash_arr
                        a0 = mem64[a1 + t1 * 8]
                        mem64[stack + frame.d_rem] = a0

                        // If entering an "on" dash, seed sub_buf[0] = (cur_x, cur_y)
                        t1 &= 1
                        if t1 == 0 then
                            a2 = mem64[stack + frame.sub_buf]
                            t0 = mem64[stack + frame.cur_x]
                            mem64[a2 + VecPoint.x] = t0
                            t0 = mem64[stack + frame.cur_y]
                            mem64[a2 + VecPoint.y] = t0
                            t0 = 1
                            mem64[stack + frame.sub_cnt] = t0
                        end
                    end
                end

            .next_dseg:
                t0 = mem64[stack + frame.seg_i]
                t0 += 1
                mem64[stack + frame.seg_i] = t0
                t1 = mem64[stack + frame.n_segs]
            end

            // Flush any remaining active "on" dash
            a2 = mem64[stack + frame.sub_cnt]
            if a2 >=u 1 then
                a0 := ctx
                a1 = mem64[stack + frame.sub_buf]
                a3 = 0
                invoke _stroke_contour_edges
                goto .restore
            end
            r0 = 1
        .restore:
            t0 = mem64[stack + frame.mark]
            mem64[ctx + RenderCtx.arena_pos] = t0
        .done:
        end
        ret
    end

// ============================================================================
// Exact Analytic Signed-Area Scanline Rasterizer (Spec 13 §10)
// ============================================================================

// _rast_span_row(row_area: *i32, row_cover: *i32, width: u64, xa_q8: i64, xb_q8: i64, dy_signed: i64)
// Integrates one sub-segment inside a single scanline into row_area[0..width-1] and row_cover[0..width].
// row_cover[0] accumulates edges left of x=0; row_cover[col+1] accumulates column `col`.
// Uses proved mirror symmetry: swapping (xa, xb) while preserving dy_signed gives identical trapezoidal areas!
_rast_span_row:
    do
        let area_in @ abi.arg0, cov_in @ abi.arg1, w_in @ abi.arg2
        let xa_in @ abi.arg3, xb_in @ abi.arg4, dy_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if dy_in == 0 then
            ret
        end

        // Ensure xa_in <= xb_in (mirror symmetry preserves exact area & signed dy!)
        if xa_in >s xb_in then
            t0 := xa_in
            xa_in := xb_in
            xb_in := t0
        end

        // Fast path: vertical or single-column span
        t0 := xa_in
        t0 >>>= 8                               // col0
        t1 := xb_in
        if xa_in ~= xb_in then
            t1 -= 1
        end
        t1 >>>= 8                               // col1
        if t0 == t1 then
            if t0 <s 0 then
                t1:32 = mem32[cov_in]
                t1 <<= 32
                t1 >>>= 32
                t1 += dy_in
                mem32[cov_in] = t1:32
            elseif t0 <s w_in then
                // fx0 = xa - (col << 8), fx1 = xb - (col << 8), area += dy * (512 - fx0 - fx1)
                t1 := t0
                t1 <<= 8
                xa_in -= t1
                xb_in -= t1
                xb_in += xa_in
                xa_in = 512
                xa_in -= xb_in
                xa_in *= dy_in

                t1:32 = mem32[area_in + t0 * 4]
                t1 <<= 32
                t1 >>>= 32
                t1 += xa_in
                mem32[area_in + t0 * 4] = t1:32

                t0 += 1
                t1:32 = mem32[cov_in + t0 * 4]
                t1 <<= 32
                t1 >>>= 32
                t1 += dy_in
                mem32[cov_in + t0 * 4] = t1:32
            end
            ret
        end

        // Multi-column span: walk column by column from xa_in to xb_in
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(area_p: u64, cov_p: u64, width: u64, xa0: i64, xb0: i64, dx_tot: i64, dy_tot: i64, prev_y: i64), align 16
            let cx_r @ abi.s0, nx @ abi.s1, col @ abi.s2, ny @ abi.s3, seg_dy @ abi.s4, dx_r @ abi.s5

            mem64[stack + frame.area_p] = area_in
            mem64[stack + frame.cov_p] = cov_in
            mem64[stack + frame.width] = w_in
            mem64[stack + frame.xa0] = xa_in
            mem64[stack + frame.xb0] = xb_in
            dx_r := xb_in
            dx_r -= xa_in                       // > 0
            mem64[stack + frame.dx_tot] = dx_r
            mem64[stack + frame.dy_tot] = dy_in

            cx_r := xa_in
            t0 = 0
            mem64[stack + frame.prev_y] = t0
            t1 = mem64[stack + frame.xb0]
            while cx_r <s t1 do
                col := cx_r
                col >>>= 8
                nx := col
                nx += 1
                nx <<= 8
                t0 = mem64[stack + frame.xb0]
                if nx >=s t0 then
                    nx := t0
                    ny = mem64[stack + frame.dy_tot]
                else
                    // ny = round((nx - xa0) * dy_tot / dx_tot)
                    a0 := nx
                    t1 = mem64[stack + frame.xa0]
                    a0 -= t1
                    t1 = mem64[stack + frame.dy_tot]
                    a0 *= t1
                    a1 := dx_r
                    invoke math.divide_signed_64
                    ny := r0
                end

                t0 = mem64[stack + frame.prev_y]
                seg_dy := ny
                seg_dy -= t0
                mem64[stack + frame.prev_y] = ny

                if seg_dy ~= 0 then
                    t1 = mem64[stack + frame.width]
                    if col <s 0 then
                        a0 = mem64[stack + frame.cov_p]
                        t0:32 = mem32[a0]
                        t0 <<= 32
                        t0 >>>= 32
                        t0 += seg_dy
                        mem32[a0] = t0:32
                    elseif col <s t1 then
                        t0 := col
                        t0 <<= 8
                        t1 := cx_r
                        t1 -= t0
                        a0 := nx
                        a0 -= t0
                        a1 = 512
                        a1 -= t1
                        a1 -= a0
                        a1 *= seg_dy

                        a0 = mem64[stack + frame.area_p]
                        t0:32 = mem32[a0 + col * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        t0 += a1
                        mem32[a0 + col * 4] = t0:32

                        a0 = mem64[stack + frame.cov_p]
                        t1 := col
                        t1 += 1
                        t0:32 = mem32[a0 + t1 * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        t0 += seg_dy
                        mem32[a0 + t1 * 4] = t0:32
                    end
                end
                cx_r := nx
                t1 = mem64[stack + frame.xb0]
            end
        end
        ret
    end

// rasterize_edges_to_mask(ctx: *RenderCtx, out_mask: *u8, bbox: *const BBox, winding: u32) -> ok: u64
// Banded exact analytic signed-area rasterizer: rasterizes ctx.edges_ptr into out_mask[bbox.w * bbox.h].
rasterize_edges_to_mask:
    do
        let ctx_in @ abi.arg0, mask_in @ abi.arg1, bb_in @ abi.arg2, wind_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(mask: u64, wind: u64, bx0: i64, by0: i64, bw: u64, bh: u64, row_stride_i32: u64, band_h: u64, band_buf: u64, mark: u64, band_y: u64, band_end: u64, edge_i: u64, edge_cnt: u64, x0: i64, y0: i64, x1: i64, y1: i64, dir: i64, r_start: i64, r_end: i64, row_k: i64, xa: i64, xb: i64, dy_s: i64), align 16
            let ctx @ abi.s0, area_p @ abi.s1, cov_p @ abi.s2, px @ abi.s3, acc @ abi.s4, m_row @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.mask] = mask_in
            wind_in:32 := wind_in:32
            mem64[stack + frame.wind] = wind_in

            t0:32 = mem32[bb_in + BBox.x0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.bx0] = t0

            t0:32 = mem32[bb_in + BBox.y0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.by0] = t0

            t0:32 = mem32[bb_in + BBox.w]
            mem64[stack + frame.bw] = t0
            t1:32 = mem32[bb_in + BBox.h]
            mem64[stack + frame.bh] = t1

            if t0 == 0 then
                r0 = 1
                goto .done
            end
            if t1 == 0 then
                r0 = 1
                goto .done
            end

            // Zero out_mask (bw * bh bytes)
            a0 := t0
            a0 *= t1
            a1 := mask_in
            t0 = 0
            while a0 >=u 8 do
                mem64[a1] = t0
                a1 += 8
                a0 -= 8
            end
            while a0 ~= 0 do
                mem8[a1] = t0
                a1 += 1
                a0 -= 1
            end

            t0:32 = mem32[ctx + RenderCtx.edges_count]
            mem64[stack + frame.edge_cnt] = t0
            if t0 == 0 then
                r0 = 1
                goto .done
            end

            // Per-row storage: area[bw] + cover[bw+1] = (2*bw + 1) i32s -> round up to even = (2*bw + 2) * 4 bytes
            t0 = mem64[stack + frame.bw]
            t0 <<= 1
            t0 += 2
            mem64[stack + frame.row_stride_i32] = t0
            a1 := t0
            a1 <<= 2                            // row_bytes

            // Choose band height: fit up to min(bh, 64) rows within available scratch (or min 1 row)
            t0 = mem64[ctx + RenderCtx.arena_pos]
            mem64[stack + frame.mark] = t0
            a0 = mem64[ctx + RenderCtx.arena_end]
            a0 -= t0
            a0 >>= 1                            // use at most half of remaining arena for band buffer
            movi @t1, 131072                    // cap band buffer at 128 KiB
            if a0 >u t1 then
                a0 := t1
            end
            invoke math.divide_unsigned_64
            if r0 == 0 then
                r0 = 1
            end
            t1 = mem64[stack + frame.bh]
            if r0 >u t1 then
                r0 := t1
            end
            mem64[stack + frame.band_h] = r0

            // Allocate band_buf = band_h * row_stride_i32 * 4
            a1 = mem64[stack + frame.row_stride_i32]
            a1 *= r0
            a1 <<= 2
            a0 := ctx
            invoke arena_alloc
            if r0 == 0 then
                r0 = 0
                goto .done
            end
            mem64[stack + frame.band_buf] = r0

            // Loop over horizontal bands [band_y .. band_end) relative to by0
            t0 = 0
            mem64[stack + frame.band_y] = t0
            t1 = mem64[stack + frame.bh]
            while t0 <u t1 do
                t1 := t0
                a0 = mem64[stack + frame.band_h]
                t1 += a0
                a1 = mem64[stack + frame.bh]
                if t1 >u a1 then
                    t1 := a1
                end
                mem64[stack + frame.band_end] = t1

                // Zero band_buf for (band_end - band_y) rows
                a0 := t1
                a0 -= t0
                a1 = mem64[stack + frame.row_stride_i32]
                a0 *= a1
                a0 <<= 2
                a1 = mem64[stack + frame.band_buf]
                t0 = 0
                while a0 >=u 8 do
                    mem64[a1] = t0
                    a1 += 8
                    a0 -= 8
                end
                while a0 ~= 0 do
                    mem8[a1] = t0
                    a1 += 1
                    a0 -= 1
                end

                // Band world Y subpixel bounds: [by0 + band_y, by0 + band_end) << 8
                // Visit every edge overlapping this band
                t0 = 0
                mem64[stack + frame.edge_i] = t0
                t1 = mem64[stack + frame.edge_cnt]
                while t0 <u t1 do
                    a0 := t0
                    a0 <<= 4
                    a1 = mem64[ctx + RenderCtx.edges_ptr]
                    a0 += a1

                    a1:32 = mem32[a0 + Edge.x0]
                    a1 <<= 32
                    a1 >>>= 32
                    a2:32 = mem32[a0 + Edge.y0]
                    a2 <<= 32
                    a2 >>>= 32
                    a3:32 = mem32[a0 + Edge.x1]
                    a3 <<= 32
                    a3 >>>= 32
                    a4:32 = mem32[a0 + Edge.y1]
                    a4 <<= 32
                    a4 >>>= 32

                    // Normalize y0 < y1 with dir = +1 or -1
                    if a2 <s a4 then
                        t1 = 1
                        mem64[stack + frame.x0] = a1
                        mem64[stack + frame.y0] = a2
                        mem64[stack + frame.x1] = a3
                        mem64[stack + frame.y1] = a4
                        mem64[stack + frame.dir] = t1
                    else
                        t1 = -1
                        mem64[stack + frame.x0] = a3
                        mem64[stack + frame.y0] = a4
                        mem64[stack + frame.x1] = a1
                        mem64[stack + frame.y1] = a2
                        mem64[stack + frame.dir] = t1
                    end

                    // Shift coords relative to bbox origin (bx0 << 8, by0 << 8)
                    t1 = mem64[stack + frame.bx0]
                    t1 <<= 8
                    a0 = mem64[stack + frame.x0]
                    a0 -= t1
                    mem64[stack + frame.x0] = a0
                    a0 = mem64[stack + frame.x1]
                    a0 -= t1
                    mem64[stack + frame.x1] = a0

                    t1 = mem64[stack + frame.by0]
                    t1 <<= 8
                    a0 = mem64[stack + frame.y0]
                    a0 -= t1
                    mem64[stack + frame.y0] = a0
                    a1 = mem64[stack + frame.y1]
                    a1 -= t1
                    mem64[stack + frame.y1] = a1

                    // Clip edge Y range against [band_y << 8, band_end << 8)
                    a2 = mem64[stack + frame.band_y]
                    a2 <<= 8
                    a3 = mem64[stack + frame.band_end]
                    a3 <<= 8
                    if a1 <=s a2 then
                        goto .next_edge
                    end
                    if a0 >=s a3 then
                        goto .next_edge
                    end

                    // Determine rows [r_start .. r_end) crossed inside this band
                    if a0 <s a2 then
                        a0 := a2
                    end
                    if a1 >s a3 then
                        a1 := a3
                    end
                    a0 >>>= 8
                    mem64[stack + frame.r_start] = a0
                    a1 -= 1
                    a1 >>>= 8
                    a1 += 1
                    mem64[stack + frame.r_end] = a1

                    mem64[stack + frame.row_k] = a0
                    t1 = mem64[stack + frame.r_end]
                    while a0 <s t1 do
                        // Sub-segment Y bounds inside row `a0`: [ry0, ry1]
                        a2 := a0
                        a2 <<= 8                // row top
                        a3 := a2
                        a3 += 256               // row bottom
                        t0 = mem64[stack + frame.y0]
                        if t0 >s a2 then
                            a2 := t0
                        end
                        t1 = mem64[stack + frame.y1]
                        if t1 <s a3 then
                            a3 := t1
                        end

                        // dy_s = (ry1 - ry0) * dir
                        t0 := a3
                        t0 -= a2
                        t1 = mem64[stack + frame.dir]
                        if t1 <s 0 then
                            t0 = -t0
                        end
                        mem64[stack + frame.dy_s] = t0

                        // Interpolate xa at a2 (ry0) and xb at a3 (ry1) along edge (x0,y0)->(x1,y1)
                        t0 = mem64[stack + frame.y0]
                        if a2 == t0 then
                            a4 = mem64[stack + frame.x0]
                            mem64[stack + frame.xa] = a4
                        else
                            a4 = mem64[stack + frame.x1]
                            a5 = mem64[stack + frame.x0]
                            a4 -= a5            // dx_e
                            t1 := a2
                            t1 -= t0            // ry0 - y0
                            a0 := a4
                            a0 *= t1
                            a1 = mem64[stack + frame.y1]
                            a1 -= t0            // dy_e (> 0)
                            invoke math.divide_signed_64
                            a5 = mem64[stack + frame.x0]
                            r0 += a5
                            mem64[stack + frame.xa] = r0
                        end

                        t1 = mem64[stack + frame.y1]
                        if a3 == t1 then
                            a4 = mem64[stack + frame.x1]
                            mem64[stack + frame.xb] = a4
                        else
                            a4 = mem64[stack + frame.x1]
                            a5 = mem64[stack + frame.x0]
                            a4 -= a5
                            t0 = mem64[stack + frame.y0]
                            a0 := a3
                            a0 -= t0            // ry1 - y0
                            a0 *= a4
                            a1 := t1
                            a1 -= t0            // dy_e
                            invoke math.divide_signed_64
                            a5 = mem64[stack + frame.x0]
                            r0 += a5
                            mem64[stack + frame.xb] = r0
                        end

                        // Compute row_area and row_cover pointers for (row_k - band_y)
                        t0 = mem64[stack + frame.row_k]
                        t1 = mem64[stack + frame.band_y]
                        t0 -= t1
                        t1 = mem64[stack + frame.row_stride_i32]
                        t0 *= t1
                        t0 <<= 2
                        a0 = mem64[stack + frame.band_buf]
                        a0 += t0                // row_area
                        a1 := a0
                        t1 = mem64[stack + frame.bw]
                        t1 <<= 2
                        a1 += t1                // row_cover = row_area + bw * 4

                        a2 = mem64[stack + frame.bw]
                        a3 = mem64[stack + frame.xa]
                        a4 = mem64[stack + frame.xb]
                        a5 = mem64[stack + frame.dy_s]
                        invoke _rast_span_row

                        a0 = mem64[stack + frame.row_k]
                        a0 += 1
                        mem64[stack + frame.row_k] = a0
                        t1 = mem64[stack + frame.r_end]
                    end

                .next_edge:
                    t0 = mem64[stack + frame.edge_i]
                    t0 += 1
                    mem64[stack + frame.edge_i] = t0
                    t1 = mem64[stack + frame.edge_cnt]
                end

                // Sweep every row in this band -> convert signed area to 0..255 coverage in out_mask
                t0 = mem64[stack + frame.band_y]
                mem64[stack + frame.row_k] = t0
                t1 = mem64[stack + frame.band_end]
                while t0 <u t1 do
                    t1 := t0
                    a0 = mem64[stack + frame.band_y]
                    t1 -= a0
                    a1 = mem64[stack + frame.row_stride_i32]
                    t1 *= a1
                    t1 <<= 2
                    area_p = mem64[stack + frame.band_buf]
                    area_p += t1
                    cov_p := area_p
                    a0 = mem64[stack + frame.bw]
                    a0 <<= 2
                    cov_p += a0

                    m_row = mem64[stack + frame.bw]
                    m_row *= t0
                    a0 = mem64[stack + frame.mask]
                    m_row += a0

                    // Initialize running cover with left-of-bbox cover_left = row_cover[0]
                    acc:32 = mem32[cov_p]
                    acc <<= 32
                    acc >>>= 32

                    px = 0
                    a1 = mem64[stack + frame.bw]
                    while px <u a1 do
                        // pixel_area = (acc << 9) + row_area[px]
                        t0 := acc
                        t0 <<= 9
                        t1:32 = mem32[area_p + px * 4]
                        t1 <<= 32
                        t1 >>>= 32
                        t0 += t1

                        // Update running cover for next column
                        a2 := px
                        a2 += 1
                        t1:32 = mem32[cov_p + a2 * 4]
                        t1 <<= 32
                        t1 >>>= 32
                        acc += t1

                        // Absolute signed area
                        if t0 <s 0 then
                            t0 = -t0
                        end

                        if t0 ~= 0 then
                            t1 = mem64[stack + frame.wind]
                            if t1 == WIND_EVENODD then
                                // Triangle wave modulo 2 * 131072 (0x40000)
                                movi @a2, 0x3FFFF
                                t0 &= a2
                                movi @a2, 131072
                                if t0 >u a2 then
                                    movi @a2, 262144
                                    a2 -= t0
                                    t0 := a2
                                end
                            end
                            movi @a2, 131072
                            if t0 >=u a2 then
                                t0 = 255
                            else
                                // cov = (t0 * 255 + 65536) >> 17
                                a2 := t0
                                a2 <<= 8
                                a2 -= t0
                                movi @t1, 65536
                                a2 += t1
                                a2 >>= 17
                                t0 := a2
                            end
                            mem8[m_row + px] = t0
                        end

                        px += 1
                    end

                    t0 = mem64[stack + frame.row_k]
                    t0 += 1
                    mem64[stack + frame.row_k] = t0
                    t1 = mem64[stack + frame.band_end]
                end

                t0 = mem64[stack + frame.band_end]
                mem64[stack + frame.band_y] = t0
                t1 = mem64[stack + frame.bh]
            end

            // Reclaim band buffer
            t0 = mem64[stack + frame.mark]
            mem64[ctx + RenderCtx.arena_pos] = t0
            r0 = 1
        .done:
        end
        ret
    end

// _composite_mask_paint(ctx: *RenderCtx, mask: *const u8, bbox: *const BBox, tgt: *const PaintTarget)
// Composites a coverage mask over `bbox` onto `tgt.pixels` with solid/current/gradient paint,
// opacity, optional clip mask, and linear-light blend mode.
_composite_mask_paint:
    do
        let ctx_in @ abi.arg0, mask_in @ abi.arg1, bb_in @ abi.arg2, tgt_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(mask: u64, tgt: u64, bx0: i64, by0: i64, bw: u64, bh: u64, dst_pix: u64, clip_m: u64, dst_w: u64, dst_h: u64, off_x: i64, off_y: i64, p_kind: u64, p_val: u64, op_u8: u64, b_mode: u64, cur_y: u64, cur_x: u64, cov: u64, src_c: u64), align 16
            let ctx @ abi.s0, sy @ abi.s1, sx @ abi.s2, dy @ abi.s3, dx_r @ abi.s4, m_ptr @ abi.s5
            ctx := ctx_in
            mem64[stack + frame.mask] = mask_in
            mem64[stack + frame.tgt] = tgt_in

            t0:32 = mem32[bb_in + BBox.x0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.bx0] = t0
            t0:32 = mem32[bb_in + BBox.y0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.by0] = t0
            t0:32 = mem32[bb_in + BBox.w]
            mem64[stack + frame.bw] = t0
            t0:32 = mem32[bb_in + BBox.h]
            mem64[stack + frame.bh] = t0

            t0 = mem64[tgt_in + PaintTarget.pixels]
            mem64[stack + frame.dst_pix] = t0
            t0 = mem64[tgt_in + PaintTarget.clip_mask]
            mem64[stack + frame.clip_m] = t0
            t0:32 = mem32[tgt_in + PaintTarget.width]
            mem64[stack + frame.dst_w] = t0
            t0:32 = mem32[tgt_in + PaintTarget.height]
            mem64[stack + frame.dst_h] = t0
            t0:32 = mem32[tgt_in + PaintTarget.off_x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.off_x] = t0
            t0:32 = mem32[tgt_in + PaintTarget.off_y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.off_y] = t0
            t0:32 = mem32[tgt_in + PaintTarget.paint_kind]
            mem64[stack + frame.p_kind] = t0
            t0:32 = mem32[tgt_in + PaintTarget.paint_val]
            mem64[stack + frame.p_val] = t0
            t0:32 = mem32[tgt_in + PaintTarget.opacity_u8]
            mem64[stack + frame.op_u8] = t0
            t0:32 = mem32[tgt_in + PaintTarget.blend_mode]
            mem64[stack + frame.b_mode] = t0

            if t0 == 0 then
                // ok
            end
            t0 = mem64[stack + frame.op_u8]
            if t0 == 0 then
                goto .done
            end

            t0 = 0
            mem64[stack + frame.cur_y] = t0
            t1 = mem64[stack + frame.bh]
            while t0 <u t1 do
                // sy = by0 + cur_y (in cur_surface coords); dy = sy - off_y (in dst_pix coords)
                sy = mem64[stack + frame.by0]
                sy += t0
                dy := sy
                t1 = mem64[stack + frame.off_y]
                dy -= t1
                if dy <s 0 then
                    goto .next_y
                end
                t1 = mem64[stack + frame.dst_h]
                if dy >=s t1 then
                    goto .next_y
                end

                m_ptr = mem64[stack + frame.bw]
                m_ptr *= t0
                t1 = mem64[stack + frame.mask]
                m_ptr += t1

                t0 = 0
                mem64[stack + frame.cur_x] = t0
                a0 = mem64[stack + frame.bw]
                while t0 <u a0 do
                    t1 = mem8[m_ptr + t0]
                    if t1 == 0 then
                        goto .next_x
                    end

                    sx = mem64[stack + frame.bx0]
                    sx += t0
                    dx_r := sx
                    a0 = mem64[stack + frame.off_x]
                    dx_r -= a0
                    if dx_r <s 0 then
                        goto .next_x
                    end
                    a0 = mem64[stack + frame.dst_w]
                    if dx_r >=s a0 then
                        goto .next_x
                    end

                    // Multiply coverage by opacity_u8
                    a0 = mem64[stack + frame.op_u8]
                    if a0 <u 255 then
                        t1 *= a0
                        t1 += 128
                        a0 := t1
                        a0 >>= 8
                        t1 += a0
                        t1 >>= 8
                        if t1 == 0 then
                            goto .next_x
                        end
                    end

                    // Multiply coverage by clip_mask if active (indexed in cur_surface coords sx, sy)
                    a0 = mem64[stack + frame.clip_m]
                    if a0 ~= 0 then
                        a1:32 = mem32[ctx + RenderCtx.cur_w]
                        a1 *= sy
                        a1 += sx
                        a2 = mem8[a0 + a1]
                        if a2 == 0 then
                            goto .next_x
                        end
                        if a2 <u 255 then
                            t1 *= a2
                            t1 += 128
                            a0 := t1
                            a0 >>= 8
                            t1 += a0
                            t1 >>= 8
                            if t1 == 0 then
                                goto .next_x
                            end
                        end
                    end
                    mem64[stack + frame.cov] = t1

                    // Evaluate paint color at (sx, sy)
                    a0 = mem64[stack + frame.p_kind]
                    if a0 == PAINT_SOLID then
                        a1 = mem64[stack + frame.p_val]
                    elseif a0 == PAINT_CURRENT then
                        a1:32 = mem32[ctx + RenderCtx.tint_argb]
                    else
                        // PAINT_GRAD
                        a0 := ctx
                        a1 = mem64[stack + frame.p_val]
                        a2 := sx
                        a3 := sy
                        invoke eval_gradient
                        a1 := r0
                    end

                    // Load destination pixel at dst_pix[dy * dst_w + dx]
                    t0 = mem64[stack + frame.dst_w]
                    t0 *= dy
                    t0 += dx_r
                    t0 <<= 2
                    t1 = mem64[stack + frame.dst_pix]
                    t1 += t0
                    a0:32 = mem32[t1]
                    a2 = mem64[stack + frame.cov]
                    a3 = mem64[stack + frame.b_mode]
                    invoke blend_pixel_mode

                    t0 = mem64[stack + frame.dst_w]
                    t0 *= dy
                    t0 += dx_r
                    t0 <<= 2
                    t1 = mem64[stack + frame.dst_pix]
                    mem32[t1 + t0] = r0:32

                .next_x:
                    t0 = mem64[stack + frame.cur_x]
                    t0 += 1
                    mem64[stack + frame.cur_x] = t0
                    a0 = mem64[stack + frame.bw]
                end

            .next_y:
                t0 = mem64[stack + frame.cur_y]
                t0 += 1
                mem64[stack + frame.cur_y] = t0
                t1 = mem64[stack + frame.bh]
            end
        .done:
        end
        ret
    end

// _contours_to_fill_edges(ctx: *RenderCtx) -> ok: u64
// Resets edge buffer and converts all local contours to device fill edges (implicitly closing open contours).
_contours_to_fill_edges:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ci: u64, c_cnt: u64, p_start: u64, p_cnt: u64, pi: u64, fx: i64, fy: i64), align 16
            let ctx @ abi.s0, px @ abi.s1, py @ abi.s2, nx @ abi.s3, ny @ abi.s4, pts @ abi.s5
            ctx := ctx_in

            t0 = 0
            mem32[ctx + RenderCtx.edges_count] = t0:32
            movi @t0, 0x7FFFFFFF
            mem32[ctx + RenderCtx.edge_min_x] = t0:32
            mem32[ctx + RenderCtx.edge_min_y] = t0:32
            movi @t0, -0x7FFFFFFF
            mem32[ctx + RenderCtx.edge_max_x] = t0:32
            mem32[ctx + RenderCtx.edge_max_y] = t0:32

            pts = mem64[ctx + RenderCtx.pts_ptr]
            t0:32 = mem32[ctx + RenderCtx.ctrs_count]
            mem64[stack + frame.c_cnt] = t0

            t0 = 0
            mem64[stack + frame.ci] = t0
            t1 = mem64[stack + frame.c_cnt]
            while t0 <u t1 do
                t1 := t0
                t1 <<= 4
                a0 = mem64[ctx + RenderCtx.ctrs_ptr]
                t1 += a0
                a0:32 = mem32[t1 + Contour.start]
                mem64[stack + frame.p_start] = a0
                a1:32 = mem32[t1 + Contour.count]
                mem64[stack + frame.p_cnt] = a1
                if a1 <u 2 then
                    goto .next_c
                end

                // Transform first vertex
                a0 <<= 4
                a0 += pts
                a1 = mem64[a0 + VecPoint.x]
                a2 = mem64[a0 + VecPoint.y]
                a0 := ctx
                a0 += RenderCtx.dev_ctm
                invoke mat_apply
                px := r0
                py := r1
                mem64[stack + frame.fx] = px
                mem64[stack + frame.fy] = py

                t0 = 1
                mem64[stack + frame.pi] = t0
                t1 = mem64[stack + frame.p_cnt]
                while t0 <u t1 do
                    a0 = mem64[stack + frame.p_start]
                    a0 += t0
                    a0 <<= 4
                    a0 += pts
                    a1 = mem64[a0 + VecPoint.x]
                    a2 = mem64[a0 + VecPoint.y]
                    a0 := ctx
                    a0 += RenderCtx.dev_ctm
                    invoke mat_apply
                    nx := r0
                    ny := r1

                    a0 := ctx
                    a1 := px
                    a2 := py
                    a3 := nx
                    a4 := ny
                    invoke _edge_add_dev
                    if r0 == 0 then
                        goto .done
                    end
                    px := nx
                    py := ny

                    t0 = mem64[stack + frame.pi]
                    t0 += 1
                    mem64[stack + frame.pi] = t0
                    t1 = mem64[stack + frame.p_cnt]
                end

                // Implicitly close contour for filling (Spec 13 §6.1)
                a0 := ctx
                a1 := px
                a2 := py
                a3 = mem64[stack + frame.fx]
                a4 = mem64[stack + frame.fy]
                invoke _edge_add_dev
                if r0 == 0 then
                    goto .done
                end

            .next_c:
                t0 = mem64[stack + frame.ci]
                t0 += 1
                mem64[stack + frame.ci] = t0
                t1 = mem64[stack + frame.c_cnt]
            end
            r0 = 1
        .done:
        end
        ret
    end

// _contours_to_stroke_edges(ctx: *RenderCtx) -> ok: u64
// Resets edge buffer and expands all local contours into stroke outline edges.
_contours_to_stroke_edges:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            let ctx @ abi.s0, ci @ abi.s1, c_cnt @ abi.s2
            ctx := ctx_in

            t0 = 0
            mem32[ctx + RenderCtx.edges_count] = t0:32
            movi @t0, 0x7FFFFFFF
            mem32[ctx + RenderCtx.edge_min_x] = t0:32
            mem32[ctx + RenderCtx.edge_min_y] = t0:32
            movi @t0, -0x7FFFFFFF
            mem32[ctx + RenderCtx.edge_max_x] = t0:32
            mem32[ctx + RenderCtx.edge_max_y] = t0:32

            c_cnt:32 = mem32[ctx + RenderCtx.ctrs_count]
            ci = 0
            while ci <u c_cnt do
                t0 := ci
                t0 <<= 4
                t1 = mem64[ctx + RenderCtx.ctrs_ptr]
                t0 += t1
                a1:32 = mem32[t0 + Contour.start]
                a1 <<= 4
                t1 = mem64[ctx + RenderCtx.pts_ptr]
                a1 += t1
                a2:32 = mem32[t0 + Contour.count]
                a3:32 = mem32[t0 + Contour.closed]
                a0 := ctx
                invoke _dash_and_stroke_contour
                if r0 == 0 then
                    goto .done
                end
                ci += 1
            end
            r0 = 1
        .done:
        end
        ret
    end

// paint_shape(ctx: *RenderCtx) -> ok: u64
// Renders current shape contours (fill then stroke) onto ctx.cur_pixels,
// honoring shadow, blur (reusing effects.blur_box_separable!), clip, opacity, and blend_mode.
paint_shape:
    do
        let ctx_in @ abi.arg0
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bb_f: u8[16], bb_s: u8[16], bb_u: u8[16], tgt: u8[48], st: u64, mark: u64, f_mask: u64, s_mask: u64, has_f: u64, has_s: u64, blur_rad: u64, sh_rad: u64, sh_dx: i64, sh_dy: i64, op_u8: u64, sv_q16: u64, tmp_buf: u64, tmp_w: u64, tmp_h: u64, tmp_ox: i64, tmp_oy: i64, scr_row: u64, py: u64, px: u64), align 16
            let ctx @ abi.s0, st_r @ abi.s1, bx0 @ abi.s2, by0 @ abi.s3, bx1 @ abi.s4, by1 @ abi.s5
            ctx := ctx_in

            // Validate-only mode does not rasterize
            t0:32 = mem32[ctx + RenderCtx.validate_only]
            if t0 ~= 0 then
                r0 = 1
                goto .done
            end

            t0 = mem64[ctx + RenderCtx.arena_pos]
            mem64[stack + frame.mark] = t0

            // Active DrawState
            t0:32 = mem32[ctx + RenderCtx.state_top]
            movi @t1, DrawState.SIZE
            t0 *= t1
            st_r = mem64[ctx + RenderCtx.states_ptr]
            st_r += t0
            mem64[stack + frame.st] = st_r

            // Quick exit if both fill and stroke are none or opacity == 0
            t0:32 = mem32[st_r + DrawState.fill_kind]
            t1:32 = mem32[st_r + DrawState.stroke_kind]
            if t0 == PAINT_NONE then
                if t1 == PAINT_NONE then
                    r0 = 1
                    goto .done
                end
            end

            // Compute opacity_u8 = (opacity_q16 * 255 + 32768) >> 16
            t0 = mem64[st_r + DrawState.opacity_q16]
            if t0 <=s 0 then
                r0 = 1
                goto .done
            end
            t1 := t0
            t1 <<= 8
            t1 -= t0
            movi @a0, 32768
            t1 += a0
            t1 >>= 16
            if t1 >u 255 then
                t1 = 255
            end
            mem64[stack + frame.op_u8] = t1

            // Compute device blur radius & shadow radius (Spec 13 §9 & §11: max 128 px!)
            t0 = 0
            mem64[stack + frame.blur_rad] = t0
            mem64[stack + frame.sh_rad] = t0
            mem64[stack + frame.f_mask] = t0
            mem64[stack + frame.s_mask] = t0
            mem64[stack + frame.has_f] = t0
            mem64[stack + frame.has_s] = t0

            a0 = mem64[st_r + DrawState.blur_r_q16]
            a1:32 = mem32[st_r + DrawState.shadow_on]
            if a0 >s 0 then
                goto .need_sv
            end
            if a1 ~= 0 then
                goto .need_sv
            end
            goto .skip_sv

        .need_sv:
            a0 := ctx
            a0 += RenderCtx.dev_ctm
            invoke compute_max_sv_q16
            mem64[stack + frame.sv_q16] = r0

            // blur_rad = ceil(blur_r * sv)
            a0 = mem64[st_r + DrawState.blur_r_q16]
            if a0 >s 0 then
                a1 = mem64[stack + frame.sv_q16]
                invoke math.fixed_mul_q16
                if r1 ~= 0 then
                    a0 := ctx
                    a1 = ERR_LIMIT
                    invoke set_error
                    r0 = 0
                    goto .restore
                end
                movi @t0, 65535
                r0 += t0
                r0 >>= 16
                if r0 >u MAX_BLUR_RADIUS then
                    a0 := ctx
                    a1 = ERR_LIMIT
                    invoke set_error
                    r0 = 0
                    goto .restore
                end
                mem64[stack + frame.blur_rad] = r0
            end

            // shadow_rad = ceil(shadow_r * sv)
            t0:32 = mem32[st_r + DrawState.shadow_on]
            if t0 ~= 0 then
                a0 = mem64[st_r + DrawState.shadow_r]
                if a0 >s 0 then
                    a1 = mem64[stack + frame.sv_q16]
                    invoke math.fixed_mul_q16
                    if r1 ~= 0 then
                        a0 := ctx
                        a1 = ERR_LIMIT
                        invoke set_error
                        r0 = 0
                        goto .restore
                    end
                    movi @t0, 65535
                    r0 += t0
                    r0 >>= 16
                    if r0 >u MAX_BLUR_RADIUS then
                        a0 := ctx
                        a1 = ERR_LIMIT
                        invoke set_error
                        r0 = 0
                        goto .restore
                    end
                    mem64[stack + frame.sh_rad] = r0
                end

                // Transform shadow (DX, DY) by linear part of dev_ctm -> integer pixel shift (sh_dx, sh_dy)
                a0 = mem64[ctx + RenderCtx.dev_ctm + Matrix2D.a]
                a1 = mem64[st_r + DrawState.shadow_dx]
                invoke math.fixed_mul_q16
                bx0 := r0
                a0 = mem64[ctx + RenderCtx.dev_ctm + Matrix2D.c]
                a1 = mem64[st_r + DrawState.shadow_dy]
                invoke math.fixed_mul_q16
                bx0 += r0
                movi @t0, math.FIXED_HALF
                bx0 += t0
                bx0 >>>= 16
                mem64[stack + frame.sh_dx] = bx0

                a0 = mem64[ctx + RenderCtx.dev_ctm + Matrix2D.b]
                a1 = mem64[st_r + DrawState.shadow_dx]
                invoke math.fixed_mul_q16
                by0 := r0
                a0 = mem64[ctx + RenderCtx.dev_ctm + Matrix2D.d]
                a1 = mem64[st_r + DrawState.shadow_dy]
                invoke math.fixed_mul_q16
                by0 += r0
                movi @t0, math.FIXED_HALF
                by0 += t0
                by0 >>>= 16
                mem64[stack + frame.sh_dy] = by0
            end

        .skip_sv:
            // Expand clip bounds by max(blur_rad, sh_rad + |sh_dx|, |sh_dy|) when rasterizing masks
            // 1. Rasterize FILL mask if fill_kind != PAINT_NONE
            t0:32 = mem32[st_r + DrawState.fill_kind]
            if t0 ~= PAINT_NONE then
                a0 := ctx
                invoke _contours_to_fill_edges
                if r0 == 0 then
                    a0 := ctx
                    a1 = ERR_OUT_OF_MEMORY
                    invoke set_error
                    goto .restore
                end
                t0:32 = mem32[ctx + RenderCtx.edges_count]
                if t0 ~= 0 then
                    // Clamp edge bbox to [0..cur_w) x [0..cur_h) (or expanded if blur/shadow active)
                    bx0:32 = mem32[ctx + RenderCtx.edge_min_x]
                    bx0 <<= 32
                    bx0 >>>= 32
                    by0:32 = mem32[ctx + RenderCtx.edge_min_y]
                    by0 <<= 32
                    by0 >>>= 32
                    bx1:32 = mem32[ctx + RenderCtx.edge_max_x]
                    bx1 <<= 32
                    bx1 >>>= 32
                    by1:32 = mem32[ctx + RenderCtx.edge_max_y]
                    by1 <<= 32
                    by1 >>>= 32

                    if bx0 <s 0 then
                        bx0 = 0
                    end
                    if by0 <s 0 then
                        by0 = 0
                    end
                    t0:32 = mem32[ctx + RenderCtx.cur_w]
                    if bx1 >s t0 then
                        bx1 := t0
                    end
                    t0:32 = mem32[ctx + RenderCtx.cur_h]
                    if by1 >s t0 then
                        by1 := t0
                    end

                    if bx0 <s bx1 then
                        if by0 <s by1 then
                            mem32[stack + frame.bb_f + BBox.x0] = bx0:32
                            mem32[stack + frame.bb_f + BBox.y0] = by0:32
                            bx1 -= bx0
                            by1 -= by0
                            mem32[stack + frame.bb_f + BBox.w] = bx1:32
                            mem32[stack + frame.bb_f + BBox.h] = by1:32

                            a0 := ctx
                            a1 := bx1
                            a1 *= by1
                            invoke arena_alloc
                            if r0 == 0 then
                                a0 := ctx
                                a1 = ERR_OUT_OF_MEMORY
                                invoke set_error
                                goto .restore
                            end
                            mem64[stack + frame.f_mask] = r0

                            a1 := r0
                            a0 := ctx
                            addr_stack @a2, frame.bb_f
                            a3:32 = mem32[st_r + DrawState.winding]
                            invoke rasterize_edges_to_mask
                            if r0 == 0 then
                                a0 := ctx
                                a1 = ERR_OUT_OF_MEMORY
                                invoke set_error
                                goto .restore
                            end
                            t0 = 1
                            mem64[stack + frame.has_f] = t0
                        end
                    end
                end
            end

            // 2. Rasterize STROKE mask if stroke_kind != PAINT_NONE
            t0:32 = mem32[st_r + DrawState.stroke_kind]
            if t0 ~= PAINT_NONE then
                a0 := ctx
                invoke _contours_to_stroke_edges
                if r0 == 0 then
                    a0 := ctx
                    a1 = ERR_OUT_OF_MEMORY
                    invoke set_error
                    goto .restore
                end
                t0:32 = mem32[ctx + RenderCtx.edges_count]
                if t0 ~= 0 then
                    bx0:32 = mem32[ctx + RenderCtx.edge_min_x]
                    bx0 <<= 32
                    bx0 >>>= 32
                    by0:32 = mem32[ctx + RenderCtx.edge_min_y]
                    by0 <<= 32
                    by0 >>>= 32
                    bx1:32 = mem32[ctx + RenderCtx.edge_max_x]
                    bx1 <<= 32
                    bx1 >>>= 32
                    by1:32 = mem32[ctx + RenderCtx.edge_max_y]
                    by1 <<= 32
                    by1 >>>= 32

                    if bx0 <s 0 then
                        bx0 = 0
                    end
                    if by0 <s 0 then
                        by0 = 0
                    end
                    t0:32 = mem32[ctx + RenderCtx.cur_w]
                    if bx1 >s t0 then
                        bx1 := t0
                    end
                    t0:32 = mem32[ctx + RenderCtx.cur_h]
                    if by1 >s t0 then
                        by1 := t0
                    end

                    if bx0 <s bx1 then
                        if by0 <s by1 then
                            mem32[stack + frame.bb_s + BBox.x0] = bx0:32
                            mem32[stack + frame.bb_s + BBox.y0] = by0:32
                            bx1 -= bx0
                            by1 -= by0
                            mem32[stack + frame.bb_s + BBox.w] = bx1:32
                            mem32[stack + frame.bb_s + BBox.h] = by1:32

                            a0 := ctx
                            a1 := bx1
                            a1 *= by1
                            invoke arena_alloc
                            if r0 == 0 then
                                a0 := ctx
                                a1 = ERR_OUT_OF_MEMORY
                                invoke set_error
                                goto .restore
                            end
                            mem64[stack + frame.s_mask] = r0

                            a1 := r0
                            a0 := ctx
                            addr_stack @a2, frame.bb_s
                            a3 = WIND_NONZERO
                            invoke rasterize_edges_to_mask
                            if r0 == 0 then
                                a0 := ctx
                                a1 = ERR_OUT_OF_MEMORY
                                invoke set_error
                                goto .restore
                            end
                            t0 = 1
                            mem64[stack + frame.has_s] = t0
                        end
                    end
                end
            end

            // Nothing visible -> done!
            t0 = mem64[stack + frame.has_f]
            t1 = mem64[stack + frame.has_s]
            t0 |= t1
            if t0 == 0 then
                r0 = 1
                goto .restore
            end

            // Compute union bbox of fill & stroke in bb_u (bx0, by0, bx1, by1)
            movi @bx0, 0x7FFFFFFF
            movi @by0, 0x7FFFFFFF
            movi @bx1, -0x7FFFFFFF
            movi @by1, -0x7FFFFFFF
            t0 = mem64[stack + frame.has_f]
            if t0 ~= 0 then
                bx0:32 = mem32[stack + frame.bb_f + BBox.x0]
                bx0 <<= 32
                bx0 >>>= 32
                by0:32 = mem32[stack + frame.bb_f + BBox.y0]
                by0 <<= 32
                by0 >>>= 32
                t1:32 = mem32[stack + frame.bb_f + BBox.w]
                bx1 := bx0
                bx1 += t1
                t1:32 = mem32[stack + frame.bb_f + BBox.h]
                by1 := by0
                by1 += t1
            end
            t0 = mem64[stack + frame.has_s]
            if t0 ~= 0 then
                a0:32 = mem32[stack + frame.bb_s + BBox.x0]
                a0 <<= 32
                a0 >>>= 32
                if a0 <s bx0 then
                    bx0 := a0
                end
                t1:32 = mem32[stack + frame.bb_s + BBox.w]
                a0 += t1
                if a0 >s bx1 then
                    bx1 := a0
                end
                a0:32 = mem32[stack + frame.bb_s + BBox.y0]
                a0 <<= 32
                a0 >>>= 32
                if a0 <s by0 then
                    by0 := a0
                end
                t1:32 = mem32[stack + frame.bb_s + BBox.h]
                a0 += t1
                if a0 >s by1 then
                    by1 := a0
                end
            end
            mem32[stack + frame.bb_u + BBox.x0] = bx0:32
            mem32[stack + frame.bb_u + BBox.y0] = by0:32
            t0 := bx1
            t0 -= bx0
            mem32[stack + frame.bb_u + BBox.w] = t0:32
            t0 := by1
            t0 -= by0
            mem32[stack + frame.bb_u + BBox.h] = t0:32

            // 3. Optional DROP SHADOW behind shape (Spec 13 §9: uses effects.blur_box_separable!)
            t0:32 = mem32[st_r + DrawState.shadow_on]
            if t0 ~= 0 then
                // Padded shadow temp buffer: [bx0 - sh_rad, bx1 + sh_rad) x [by0 - sh_rad, by1 + sh_rad)
                t0 = mem64[stack + frame.sh_rad]
                a0 := bx0
                a0 -= t0
                mem64[stack + frame.tmp_ox] = a0
                a1 := by0
                a1 -= t0
                mem64[stack + frame.tmp_oy] = a1

                t1 := t0
                t1 <<= 1
                a2:32 = mem32[stack + frame.bb_u + BBox.w]
                a2 += t1
                mem64[stack + frame.tmp_w] = a2
                a3:32 = mem32[stack + frame.bb_u + BBox.h]
                a3 += t1
                mem64[stack + frame.tmp_h] = a3

                // Allocate zeroed u32 buffer (tmp_w * tmp_h * 4) + blur scratch row (max(w, h) * 4)
                a0 := ctx
                a1 := a2
                a1 *= a3
                a1 <<= 2
                invoke arena_alloc_zero
                if r0 == 0 then
                    a0 := ctx
                    a1 = ERR_OUT_OF_MEMORY
                    invoke set_error
                    goto .restore
                end
                mem64[stack + frame.tmp_buf] = r0

                // Fill combined unblurred shape alpha into alpha lane (bits 24..31) of tmp_buf
                t0 = mem64[stack + frame.has_f]
                if t0 ~= 0 then
                    a0 = 0
                    mem64[stack + frame.py] = a0
                    a4:32 = mem32[stack + frame.bb_f + BBox.h]
                    while a0 <u a4 do
                        a1:32 = mem32[stack + frame.bb_f + BBox.y0]
                        a1 <<= 32
                        a1 >>>= 32
                        a1 += a0
                        t1 = mem64[stack + frame.tmp_oy]
                        a1 -= t1                // dy in tmp_buf
                        a2 = mem64[stack + frame.tmp_w]
                        a1 *= a2

                        a3:32 = mem32[stack + frame.bb_f + BBox.x0]
                        a3 <<= 32
                        a3 >>>= 32
                        t1 = mem64[stack + frame.tmp_ox]
                        a3 -= t1                // dx0 in tmp_buf
                        a1 += a3
                        a1 <<= 2
                        t1 = mem64[stack + frame.tmp_buf]
                        a1 += t1

                        a2:32 = mem32[stack + frame.bb_f + BBox.w]
                        a3 := a0
                        a3 *= a2
                        t1 = mem64[stack + frame.f_mask]
                        a3 += t1

                        t0 = 0
                        while t0 <u a2 do
                            t1 = mem8[a3 + t0]
                            if t1 ~= 0 then
                                t1 <<= 24
                                mem32[a1 + t0 * 4] = t1:32
                            end
                            t0 += 1
                        end
                        a0 = mem64[stack + frame.py]
                        a0 += 1
                        mem64[stack + frame.py] = a0
                        a4:32 = mem32[stack + frame.bb_f + BBox.h]
                    end
                end

                // Union stroke alpha into tmp_buf: out_a = old_a + mul255(s_a, 255 - old_a)
                t0 = mem64[stack + frame.has_s]
                if t0 ~= 0 then
                    a0 = 0
                    mem64[stack + frame.py] = a0
                    a4:32 = mem32[stack + frame.bb_s + BBox.h]
                    while a0 <u a4 do
                        a1:32 = mem32[stack + frame.bb_s + BBox.y0]
                        a1 <<= 32
                        a1 >>>= 32
                        a1 += a0
                        t1 = mem64[stack + frame.tmp_oy]
                        a1 -= t1
                        a2 = mem64[stack + frame.tmp_w]
                        a1 *= a2

                        a3:32 = mem32[stack + frame.bb_s + BBox.x0]
                        a3 <<= 32
                        a3 >>>= 32
                        t1 = mem64[stack + frame.tmp_ox]
                        a3 -= t1
                        a1 += a3
                        a1 <<= 2
                        t1 = mem64[stack + frame.tmp_buf]
                        a1 += t1

                        a2:32 = mem32[stack + frame.bb_s + BBox.w]
                        a3 := a0
                        a3 *= a2
                        t1 = mem64[stack + frame.s_mask]
                        a3 += t1

                        t0 = 0
                        while t0 <u a2 do
                            t1 = mem8[a3 + t0]
                            if t1 ~= 0 then
                                a4:32 = mem32[a1 + t0 * 4]
                                a4 >>= 24
                                a5 = 255
                                a5 -= a4
                                t1 *= a5
                                t1 += 128
                                a5 := t1
                                a5 >>= 8
                                t1 += a5
                                t1 >>= 8
                                a4 += t1
                                if a4 >u 255 then
                                    a4 = 255
                                end
                                a4 <<= 24
                                mem32[a1 + t0 * 4] = a4:32
                            end
                            t0 += 1
                        end
                        a0 = mem64[stack + frame.py]
                        a0 += 1
                        mem64[stack + frame.py] = a0
                        a4:32 = mem32[stack + frame.bb_s + BBox.h]
                    end
                end

                // Apply separable box blur if sh_rad > 0 (reusing user/lib/gfx/blur_shadow.asm!)
                t0 = mem64[stack + frame.sh_rad]
                if t0 >u 0 then
                    a1 = mem64[stack + frame.tmp_w]
                    t1 = mem64[stack + frame.tmp_h]
                    if t1 >u a1 then
                        a1 := t1
                    end
                    a1 <<= 2
                    a0 := ctx
                    invoke arena_alloc
                    if r0 == 0 then
                        a0 := ctx
                        a1 = ERR_OUT_OF_MEMORY
                        invoke set_error
                        goto .restore
                    end
                    a5 := r0
                    a0 = mem64[stack + frame.tmp_buf]
                    a1 = mem64[stack + frame.tmp_w]
                    a2 = mem64[stack + frame.tmp_h]
                    a3 := a1
                    a4 = mem64[stack + frame.sh_rad]
                    invoke effects.blur_box_separable
                end

                // Composite translated blurred shadow onto ctx.cur_pixels tinted by shadow_color
                t0 = 0
                mem64[stack + frame.py] = t0
                a4 = mem64[stack + frame.tmp_h]
                while t0 <u a4 do
                    // Destination y = tmp_oy + py + sh_dy
                    a0 = mem64[stack + frame.tmp_oy]
                    a0 += t0
                    a1 = mem64[stack + frame.sh_dy]
                    a0 += a1
                    if a0 <s 0 then
                        goto .sh_ny
                    end
                    a1:32 = mem32[ctx + RenderCtx.cur_h]
                    if a0 >=s a1 then
                        goto .sh_ny
                    end
                    by0 := a0                   // dst_y

                    t1 = 0
                    mem64[stack + frame.px] = t1
                    a5 = mem64[stack + frame.tmp_w]
                    while t1 <u a5 do
                        a0 = mem64[stack + frame.tmp_w]
                        a0 *= t0
                        a0 += t1
                        a0 <<= 2
                        a1 = mem64[stack + frame.tmp_buf]
                        a2:32 = mem32[a1 + a0]
                        a2 >>= 24               // blurred shadow alpha
                        if a2 == 0 then
                            goto .sh_nx
                        end

                        // Destination x = tmp_ox + px + sh_dx
                        a0 = mem64[stack + frame.tmp_ox]
                        a0 += t1
                        a1 = mem64[stack + frame.sh_dx]
                        a0 += a1
                        if a0 <s 0 then
                            goto .sh_nx
                        end
                        a1:32 = mem32[ctx + RenderCtx.cur_w]
                        if a0 >=s a1 then
                            goto .sh_nx
                        end
                        bx0 := a0               // dst_x

                        // Multiply by opacity_u8 and cur_clip
                        a0 = mem64[stack + frame.op_u8]
                        if a0 <u 255 then
                            a2 *= a0
                            a2 += 128
                            a0 := a2
                            a0 >>= 8
                            a2 += a0
                            a2 >>= 8
                            if a2 == 0 then
                                goto .sh_nx
                            end
                        end
                        a0 = mem64[ctx + RenderCtx.cur_clip]
                        if a0 ~= 0 then
                            a1:32 = mem32[ctx + RenderCtx.cur_w]
                            a1 *= by0
                            a1 += bx0
                            a3 = mem8[a0 + a1]
                            if a3 == 0 then
                                goto .sh_nx
                            end
                            if a3 <u 255 then
                                a2 *= a3
                                a2 += 128
                                a0 := a2
                                a0 >>= 8
                                a2 += a0
                                a2 >>= 8
                                if a2 == 0 then
                                    goto .sh_nx
                                end
                            end
                        end

                        a0:32 = mem32[ctx + RenderCtx.cur_w]
                        a0 *= by0
                        a0 += bx0
                        a0 <<= 2
                        a1 = mem64[ctx + RenderCtx.cur_pixels]
                        a0:32 = mem32[a1 + a0]
                        a1:32 = mem32[st_r + DrawState.shadow_color]
                        a3:32 = mem32[st_r + DrawState.blend_mode]
                        invoke blend_pixel_mode
                        a2 := r0

                        a0:32 = mem32[ctx + RenderCtx.cur_w]
                        a0 *= by0
                        a0 += bx0
                        a0 <<= 2
                        a1 = mem64[ctx + RenderCtx.cur_pixels]
                        mem32[a1 + a0] = a2:32

                    .sh_nx:
                        t0 = mem64[stack + frame.py]
                        t1 = mem64[stack + frame.px]
                        t1 += 1
                        mem64[stack + frame.px] = t1
                        a5 = mem64[stack + frame.tmp_w]
                    end
                .sh_ny:
                    t0 = mem64[stack + frame.py]
                    t0 += 1
                    mem64[stack + frame.py] = t0
                    a4 = mem64[stack + frame.tmp_h]
                end
            end

            // 4. Paint FILL then STROKE: either directly onto cur_pixels (blur_rad == 0)
            //    or into a padded temp RGBA buffer, box-blurred via effects.blur_box_separable, then composited!
            t0 = mem64[stack + frame.blur_rad]
            if t0 == 0 then
                // Direct composite onto ctx.cur_pixels
                t0 = mem64[ctx + RenderCtx.cur_pixels]
                mem64[stack + frame.tgt + PaintTarget.pixels] = t0
                t0 = mem64[ctx + RenderCtx.cur_clip]
                mem64[stack + frame.tgt + PaintTarget.clip_mask] = t0
                t0:32 = mem32[ctx + RenderCtx.cur_w]
                mem32[stack + frame.tgt + PaintTarget.width] = t0:32
                t0:32 = mem32[ctx + RenderCtx.cur_h]
                mem32[stack + frame.tgt + PaintTarget.height] = t0:32
                t0 = 0
                mem32[stack + frame.tgt + PaintTarget.off_x] = t0:32
                mem32[stack + frame.tgt + PaintTarget.off_y] = t0:32
                t0 = mem64[stack + frame.op_u8]
                mem32[stack + frame.tgt + PaintTarget.opacity_u8] = t0:32
                t0:32 = mem32[st_r + DrawState.blend_mode]
                mem32[stack + frame.tgt + PaintTarget.blend_mode] = t0:32

                t0 = mem64[stack + frame.has_f]
                if t0 ~= 0 then
                    t0:32 = mem32[st_r + DrawState.fill_kind]
                    mem32[stack + frame.tgt + PaintTarget.paint_kind] = t0:32
                    t0:32 = mem32[st_r + DrawState.fill_val]
                    mem32[stack + frame.tgt + PaintTarget.paint_val] = t0:32
                    a0 := ctx
                    a1 = mem64[stack + frame.f_mask]
                    addr_stack @a2, frame.bb_f
                    addr_stack @a3, frame.tgt
                    invoke _composite_mask_paint
                end

                t0 = mem64[stack + frame.has_s]
                if t0 ~= 0 then
                    t0:32 = mem32[st_r + DrawState.stroke_kind]
                    mem32[stack + frame.tgt + PaintTarget.paint_kind] = t0:32
                    t0:32 = mem32[st_r + DrawState.stroke_val]
                    mem32[stack + frame.tgt + PaintTarget.paint_val] = t0:32
                    a0 := ctx
                    a1 = mem64[stack + frame.s_mask]
                    addr_stack @a2, frame.bb_s
                    addr_stack @a3, frame.tgt
                    invoke _composite_mask_paint
                end
            else
                // Blurred shape path (Spec 13 §9):
                // Allocate padded transparent temp RGBA buffer around bb_u
                a0:32 = mem32[stack + frame.bb_u + BBox.x0]
                a0 <<= 32
                a0 >>>= 32
                a0 -= t0
                mem64[stack + frame.tmp_ox] = a0
                a1:32 = mem32[stack + frame.bb_u + BBox.y0]
                a1 <<= 32
                a1 >>>= 32
                a1 -= t0
                mem64[stack + frame.tmp_oy] = a1

                t1 := t0
                t1 <<= 1
                a2:32 = mem32[stack + frame.bb_u + BBox.w]
                a2 += t1
                mem64[stack + frame.tmp_w] = a2
                a3:32 = mem32[stack + frame.bb_u + BBox.h]
                a3 += t1
                mem64[stack + frame.tmp_h] = a3

                a0 := ctx
                a1 := a2
                a1 *= a3
                a1 <<= 2
                invoke arena_alloc_zero
                if r0 == 0 then
                    a0 := ctx
                    a1 = ERR_OUT_OF_MEMORY
                    invoke set_error
                    goto .restore
                end
                mem64[stack + frame.tmp_buf] = r0

                // Paint fill + stroke into tmp_buf (unclipped, source-over)
                mem64[stack + frame.tgt + PaintTarget.pixels] = r0
                t0 = 0
                mem64[stack + frame.tgt + PaintTarget.clip_mask] = t0
                t0 = mem64[stack + frame.tmp_w]
                mem32[stack + frame.tgt + PaintTarget.width] = t0:32
                t0 = mem64[stack + frame.tmp_h]
                mem32[stack + frame.tgt + PaintTarget.height] = t0:32
                t0 = mem64[stack + frame.tmp_ox]
                mem32[stack + frame.tgt + PaintTarget.off_x] = t0:32
                t0 = mem64[stack + frame.tmp_oy]
                mem32[stack + frame.tgt + PaintTarget.off_y] = t0:32
                t0 = mem64[stack + frame.op_u8]
                mem32[stack + frame.tgt + PaintTarget.opacity_u8] = t0:32
                t0 = BLEND_SOURCE_OVER
                mem32[stack + frame.tgt + PaintTarget.blend_mode] = t0:32

                t0 = mem64[stack + frame.has_f]
                if t0 ~= 0 then
                    t0:32 = mem32[st_r + DrawState.fill_kind]
                    mem32[stack + frame.tgt + PaintTarget.paint_kind] = t0:32
                    t0:32 = mem32[st_r + DrawState.fill_val]
                    mem32[stack + frame.tgt + PaintTarget.paint_val] = t0:32
                    a0 := ctx
                    a1 = mem64[stack + frame.f_mask]
                    addr_stack @a2, frame.bb_f
                    addr_stack @a3, frame.tgt
                    invoke _composite_mask_paint
                end

                t0 = mem64[stack + frame.has_s]
                if t0 ~= 0 then
                    t0:32 = mem32[st_r + DrawState.stroke_kind]
                    mem32[stack + frame.tgt + PaintTarget.paint_kind] = t0:32
                    t0:32 = mem32[st_r + DrawState.stroke_val]
                    mem32[stack + frame.tgt + PaintTarget.paint_val] = t0:32
                    a0 := ctx
                    a1 = mem64[stack + frame.s_mask]
                    addr_stack @a2, frame.bb_s
                    addr_stack @a3, frame.tgt
                    invoke _composite_mask_paint
                end

                // Premultiply -> effects.blur_box_separable -> unpremultiply & composite onto cur_pixels
                a0 = mem64[stack + frame.tmp_buf]
                a1 = mem64[stack + frame.tmp_w]
                a2 = mem64[stack + frame.tmp_h]
                a1 *= a2
                invoke blit.premul_buffer

                a1 = mem64[stack + frame.tmp_w]
                t1 = mem64[stack + frame.tmp_h]
                if t1 >u a1 then
                    a1 := t1
                end
                a1 <<= 2
                a0 := ctx
                invoke arena_alloc
                if r0 == 0 then
                    a0 := ctx
                    a1 = ERR_OUT_OF_MEMORY
                    invoke set_error
                    goto .restore
                end
                a5 := r0
                a0 = mem64[stack + frame.tmp_buf]
                a1 = mem64[stack + frame.tmp_w]
                a2 = mem64[stack + frame.tmp_h]
                a3 := a1
                a4 = mem64[stack + frame.blur_rad]
                invoke effects.blur_box_separable

                // Composite blurred pixels back onto ctx.cur_pixels
                t0 = 0
                mem64[stack + frame.py] = t0
                a4 = mem64[stack + frame.tmp_h]
                while t0 <u a4 do
                    by0 = mem64[stack + frame.tmp_oy]
                    by0 += t0
                    if by0 <s 0 then
                        goto .bl_ny
                    end
                    a1:32 = mem32[ctx + RenderCtx.cur_h]
                    if by0 >=s a1 then
                        goto .bl_ny
                    end

                    t1 = 0
                    mem64[stack + frame.px] = t1
                    a5 = mem64[stack + frame.tmp_w]
                    while t1 <u a5 do
                        a0 = mem64[stack + frame.tmp_w]
                        a0 *= t0
                        a0 += t1
                        a0 <<= 2
                        a1 = mem64[stack + frame.tmp_buf]
                        a0:32 = mem32[a1 + a0]
                        if a0 == 0 then
                            goto .bl_nx
                        end

                        bx0 = mem64[stack + frame.tmp_ox]
                        bx0 += t1
                        if bx0 <s 0 then
                            goto .bl_nx
                        end
                        a1:32 = mem32[ctx + RenderCtx.cur_w]
                        if bx0 >=s a1 then
                            goto .bl_nx
                        end

                        invoke blit.unpremul_px
                        a1 := r0                // straight ARGB8888
                        a2 = 255
                        a0 = mem64[ctx + RenderCtx.cur_clip]
                        if a0 ~= 0 then
                            a3:32 = mem32[ctx + RenderCtx.cur_w]
                            a3 *= by0
                            a3 += bx0
                            a2 = mem8[a0 + a3]
                            if a2 == 0 then
                                goto .bl_nx
                            end
                        end
                        a0:32 = mem32[ctx + RenderCtx.cur_w]
                        a0 *= by0
                        a0 += bx0
                        a0 <<= 2
                        a3 = mem64[ctx + RenderCtx.cur_pixels]
                        a0:32 = mem32[a3 + a0]
                        a3:32 = mem32[st_r + DrawState.blend_mode]
                        invoke blend_pixel_mode
                        a2 := r0

                        a0:32 = mem32[ctx + RenderCtx.cur_w]
                        a0 *= by0
                        a0 += bx0
                        a0 <<= 2
                        a3 = mem64[ctx + RenderCtx.cur_pixels]
                        mem32[a3 + a0] = a2:32

                    .bl_nx:
                        t0 = mem64[stack + frame.py]
                        t1 = mem64[stack + frame.px]
                        t1 += 1
                        mem64[stack + frame.px] = t1
                        a5 = mem64[stack + frame.tmp_w]
                    end
                .bl_ny:
                    t0 = mem64[stack + frame.py]
                    t0 += 1
                    mem64[stack + frame.py] = t0
                    a4 = mem64[stack + frame.tmp_h]
                end
            end

            r0 = 1
        .restore:
            t0 = mem64[stack + frame.mark]
            mem64[ctx + RenderCtx.arena_pos] = t0
        .done:
        end
        ret
    end

// apply_clip_path(ctx: *RenderCtx, winding: u32) -> ok: u64
// Rasterizes current shape contours with `winding` into a device-space coverage mask,
// intersects with existing ctx.cur_clip, and pushes onto ctx.clips_ptr.
apply_clip_path:
    do
        let ctx_in @ abi.arg0, wind_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(bb: u8[16], mark: u64, wind: u64), align 16
            let ctx @ abi.s0, new_m @ abi.s1, old_m @ abi.s2, tot @ abi.s3
            ctx := ctx_in
            wind_in:32 := wind_in:32
            mem64[stack + frame.wind] = wind_in

            t0 = mem64[ctx + RenderCtx.arena_pos]
            mem64[stack + frame.mark] = t0

            a0 := ctx
            invoke _contours_to_fill_edges
            if r0 == 0 then
                a0 := ctx
                a1 = ERR_OUT_OF_MEMORY
                invoke set_error
                goto .done
            end

            // Allocate full cur_w * cur_h coverage mask from arena
            t0:32 = mem32[ctx + RenderCtx.cur_w]
            t1:32 = mem32[ctx + RenderCtx.cur_h]
            tot := t0
            tot *= t1
            a0 := ctx
            a1 := tot
            invoke arena_alloc
            if r0 == 0 then
                a0 := ctx
                a1 = ERR_OUT_OF_MEMORY
                invoke set_error
                goto .done
            end
            new_m := r0

            t0 = 0
            mem32[stack + frame.bb + BBox.x0] = t0:32
            mem32[stack + frame.bb + BBox.y0] = t0:32
            t0:32 = mem32[ctx + RenderCtx.cur_w]
            mem32[stack + frame.bb + BBox.w] = t0:32
            t0:32 = mem32[ctx + RenderCtx.cur_h]
            mem32[stack + frame.bb + BBox.h] = t0:32

            a0 := ctx
            a1 := new_m
            addr_stack @a2, frame.bb
            a3 = mem64[stack + frame.wind]
            invoke rasterize_edges_to_mask
            if r0 == 0 then
                a0 := ctx
                a1 = ERR_OUT_OF_MEMORY
                invoke set_error
                goto .done
            end

            // Intersect with previous clip mask if present
            old_m = mem64[ctx + RenderCtx.cur_clip]
            if old_m ~= 0 then
                a0 = 0
                while a0 <u tot do
                    t0 = mem8[new_m + a0]
                    t1 = mem8[old_m + a0]
                    t0 *= t1
                    t0 += 128
                    t1 := t0
                    t1 >>= 8
                    t0 += t1
                    t0 >>= 8
                    mem8[new_m + a0] = t0
                    a0 += 1
                end
            end

            // Push ClipEntry onto ctx.clips_ptr[clip_top]
            t0:32 = mem32[ctx + RenderCtx.clip_top]
            t1 := t0
            t1 <<= 4                            // ClipEntry.SIZE == 16
            a0 = mem64[ctx + RenderCtx.clips_ptr]
            t1 += a0
            mem64[t1 + ClipEntry.prev_mask] = old_m
            a0 = mem64[stack + frame.mark]
            mem64[t1 + ClipEntry.arena_mark] = a0
            t0 += 1
            mem32[ctx + RenderCtx.clip_top] = t0:32
            mem64[ctx + RenderCtx.cur_clip] = new_m

            r0 = 1
        .done:
        end
        ret
    end

// draw_image_rect(ctx: *RenderCtx, args: *const ImageArgs) -> ok: u64
// Draws decoded embedded PNG raster (DEF_RASTER, RGBA byte order) into local rect (x, y, w, h).
draw_image_rect:
    do
        let ctx_in @ abi.arg0, args_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let r0 @ abi.ret0, r1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(img_pix: u64, img_w: u64, img_h: u64, rx: i64, ry: i64, rw: i64, rh: i64, x0: i64, y0: i64, x1: i64, y1: i64, op_u8: u64, b_mode: u64, py: i64, px: i64, sx_i: u64, sy_i: u64), align 16
            let ctx @ abi.s0, def @ abi.s1, st @ abi.s2, lx @ abi.s3, ly @ abi.s4, argb @ abi.s5
            ctx := ctx_in

            t0:32 = mem32[ctx + RenderCtx.validate_only]
            if t0 ~= 0 then
                r0 = 1
                goto .done
            end

            t0 = mem64[args_in + ImageArgs.def_idx]
            t0 <<= 6
            def = mem64[ctx + RenderCtx.defs_ptr]
            def += t0
            t0 = mem64[def + DefEntry.data_off]
            mem64[stack + frame.img_pix] = t0
            t0 = mem64[def + DefEntry.data_len]
            t1:32 := t0:32
            mem64[stack + frame.img_w] = t1
            t0 >>= 32
            mem64[stack + frame.img_h] = t0

            t0 = mem64[args_in + ImageArgs.x]
            mem64[stack + frame.rx] = t0
            t0 = mem64[args_in + ImageArgs.y]
            mem64[stack + frame.ry] = t0
            t0 = mem64[args_in + ImageArgs.w]
            mem64[stack + frame.rw] = t0
            t0 = mem64[args_in + ImageArgs.h]
            mem64[stack + frame.rh] = t0

            // Compute dev_ctm & inv_ctm
            a0 := ctx
            invoke compute_dev_ctm
            if r0 == 0 then
                goto .done
            end

            // Active state opacity & blend mode
            t0:32 = mem32[ctx + RenderCtx.state_top]
            movi @t1, DrawState.SIZE
            t0 *= t1
            st = mem64[ctx + RenderCtx.states_ptr]
            st += t0
            t0 = mem64[st + DrawState.opacity_q16]
            if t0 <=s 0 then
                r0 = 1
                goto .done
            end
            t1 := t0
            t1 <<= 8
            t1 -= t0
            movi @a0, 32768
            t1 += a0
            t1 >>= 16
            if t1 >u 255 then
                t1 = 255
            end
            mem64[stack + frame.op_u8] = t1
            t0:32 = mem32[st + DrawState.blend_mode]
            mem64[stack + frame.b_mode] = t0

            // Compute device bounding box of 4 transformed corners
            movi @t0, 0x7FFFFFFF
            mem64[stack + frame.x0] = t0
            mem64[stack + frame.y0] = t0
            movi @t0, -0x7FFFFFFF
            mem64[stack + frame.x1] = t0
            mem64[stack + frame.y1] = t0

            // Corner loop k = 0..3
            lx = 0
            while lx <u 4 do
                a1 = mem64[stack + frame.rx]
                t0 := lx
                t0 &= 1
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.rw]
                    a1 += t1
                end
                a2 = mem64[stack + frame.ry]
                t0 := lx
                t0 &= 2
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.rh]
                    a2 += t1
                end
                a0 := ctx
                a0 += RenderCtx.dev_ctm
                invoke mat_apply

                t0 := r0
                t0 >>>= 16
                t1 = mem64[stack + frame.x0]
                if t0 <s t1 then
                    mem64[stack + frame.x0] = t0
                end
                t0 := r0
                movi @t1, 65535
                t0 += t1
                t0 >>>= 16
                t1 = mem64[stack + frame.x1]
                if t0 >s t1 then
                    mem64[stack + frame.x1] = t0
                end

                t0 := r1
                t0 >>>= 16
                t1 = mem64[stack + frame.y0]
                if t0 <s t1 then
                    mem64[stack + frame.y0] = t0
                end
                t0 := r1
                movi @t1, 65535
                t0 += t1
                t0 >>>= 16
                t1 = mem64[stack + frame.y1]
                if t0 >s t1 then
                    mem64[stack + frame.y1] = t0
                end
                lx += 1
            end

            // Clamp bbox to [0..cur_w) x [0..cur_h)
            t0 = mem64[stack + frame.x0]
            if t0 <s 0 then
                t0 = 0
                mem64[stack + frame.x0] = t0
            end
            t0 = mem64[stack + frame.y0]
            if t0 <s 0 then
                t0 = 0
                mem64[stack + frame.y0] = t0
            end
            t0 = mem64[stack + frame.x1]
            t1:32 = mem32[ctx + RenderCtx.cur_w]
            if t0 >s t1 then
                mem64[stack + frame.x1] = t1
            end
            t0 = mem64[stack + frame.y1]
            t1:32 = mem32[ctx + RenderCtx.cur_h]
            if t0 >s t1 then
                mem64[stack + frame.y1] = t1
            end

            // Scanline loop
            t0 = mem64[stack + frame.y0]
            mem64[stack + frame.py] = t0
            a3 = mem64[stack + frame.y1]
            while t0 <s a3 do
                t1 = mem64[stack + frame.x0]
                mem64[stack + frame.px] = t1
                a2 = mem64[stack + frame.x1]
                while t1 <s a2 do
                    // Map pixel center (px+0.5, py+0.5) via inv_ctm -> local (lx, ly)
                    a1 := t1
                    a1 <<= 16
                    movi @a0, math.FIXED_HALF
                    a1 += a0
                    a2 = mem64[stack + frame.py]
                    a2 <<= 16
                    a2 += a0
                    a0 := ctx
                    a0 += RenderCtx.inv_ctm
                    invoke mat_apply
                    lx := r0
                    ly := r1

                    t0 = mem64[stack + frame.rx]
                    lx -= t0
                    if lx <s 0 then
                        goto .img_nx
                    end
                    t0 = mem64[stack + frame.rw]
                    if lx >=s t0 then
                        goto .img_nx
                    end
                    t0 = mem64[stack + frame.ry]
                    ly -= t0
                    if ly <s 0 then
                        goto .img_nx
                    end
                    t0 = mem64[stack + frame.rh]
                    if ly >=s t0 then
                        goto .img_nx
                    end

                    // Sample nearest texel: sx = (lx * img_w) / rw, sy = (ly * img_h) / rh
                    a0 := lx
                    a1 = mem64[stack + frame.img_w]
                    a0 *= a1
                    a1 = mem64[stack + frame.rw]
                    invoke math.divide_unsigned_64
                    t0 = mem64[stack + frame.img_w]
                    t0 -= 1
                    if r0 >u t0 then
                        r0 := t0
                    end
                    mem64[stack + frame.sx_i] = r0

                    a0 := ly
                    a1 = mem64[stack + frame.img_h]
                    a0 *= a1
                    a1 = mem64[stack + frame.rh]
                    invoke math.divide_unsigned_64
                    t0 = mem64[stack + frame.img_h]
                    t0 -= 1
                    if r0 >u t0 then
                        r0 := t0
                    end
                    mem64[stack + frame.sy_i] = r0

                    // Load RGBA8 from PNG decoded buffer and pack to 0xAARRGGBB
                    a1 := r0
                    a0 = mem64[stack + frame.img_w]
                    a0 *= a1
                    a1 = mem64[stack + frame.sx_i]
                    a0 += a1
                    a0 <<= 2
                    a1 = mem64[stack + frame.img_pix]
                    a1 += a0
                    t0 = mem8[a1 + 3]           // A
                    argb := t0
                    argb <<= 8
                    t0 = mem8[a1 + 0]           // R
                    argb |= t0
                    argb <<= 8
                    t0 = mem8[a1 + 1]           // G
                    argb |= t0
                    argb <<= 8
                    t0 = mem8[a1 + 2]           // B
                    argb |= t0

                    // Coverage = op_u8 * clip
                    a2 = mem64[stack + frame.op_u8]
                    a0 = mem64[ctx + RenderCtx.cur_clip]
                    if a0 ~= 0 then
                        a1:32 = mem32[ctx + RenderCtx.cur_w]
                        t0 = mem64[stack + frame.py]
                        a1 *= t0
                        t1 = mem64[stack + frame.px]
                        a1 += t1
                        t0 = mem8[a0 + a1]
                        if t0 == 0 then
                            goto .img_nx
                        end
                        a2 *= t0
                        a2 += 128
                        t0 := a2
                        t0 >>= 8
                        a2 += t0
                        a2 >>= 8
                    end
                    if a2 == 0 then
                        goto .img_nx
                    end

                    a0:32 = mem32[ctx + RenderCtx.cur_w]
                    t0 = mem64[stack + frame.py]
                    a0 *= t0
                    t1 = mem64[stack + frame.px]
                    a0 += t1
                    a0 <<= 2
                    a1 = mem64[ctx + RenderCtx.cur_pixels]
                    a0:32 = mem32[a1 + a0]
                    a1 := argb
                    a3 = mem64[stack + frame.b_mode]
                    invoke blend_pixel_mode
                    a2 := r0

                    a0:32 = mem32[ctx + RenderCtx.cur_w]
                    t0 = mem64[stack + frame.py]
                    a0 *= t0
                    t1 = mem64[stack + frame.px]
                    a0 += t1
                    a0 <<= 2
                    a1 = mem64[ctx + RenderCtx.cur_pixels]
                    mem32[a1 + a0] = a2:32

                .img_nx:
                    t1 = mem64[stack + frame.px]
                    t1 += 1
                    mem64[stack + frame.px] = t1
                    a2 = mem64[stack + frame.x1]
                end
                t0 = mem64[stack + frame.py]
                t0 += 1
                mem64[stack + frame.py] = t0
                a3 = mem64[stack + frame.y1]
            end
            r0 = 1
        .done:
        end
        ret
    end

end
