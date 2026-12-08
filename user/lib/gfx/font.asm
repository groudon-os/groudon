// user/lib/gfx/font.asm — Pure Dual-Arch GFNT1 Typography Engine (Rayquaza FontService)
// Dependencies: std/gfx/blit.asm, std/compress/deflate.asm, user/lib/gfx/math.asm, user/lib/gfx/color.asm
// Zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import, 100% PIC (`sysv_x64` + `aapcs64`).
// Regions: text
//
// Rendering pipeline:
//   - Unified GFNT1 pack (`fonts.gfnt`): Inter Regular/Medium/SemiBold/Bold + Roboto Mono Regular
//     (arbitrary 1..8 faces, fully bounds-checked against pack_len).
//   - Small/UI sizes (< 28 ppem): exact analytic signed-area integer outline rasterizer
//     (cover + area prefix sum), vertical blue-zone & interior h-stem grid fitting,
//     polarity-aware optical horizontal stem darkening, 4-phase 26.6 subpixel X positioning,
//     grayscale AA default (elementary HIG), and opt-in 3x RGB LCD subpixel AA with
//     balanced 5-tap FIR filter [8, 77, 86, 77, 8] / 256.
//   - Display sizes (>= 28 ppem or FLAG_FORCE_MSDF): pure-integer bilinear Chlumsky MTSDF
//     evaluator (median(R, G, B) + true-SDF A safety gate) with on-demand zlib chunk inflation.
//   - True 12-bit IEC 61966-2-1 linear-light compositing via color.to_linear12 / color.from_linear12
//     plus 8-bucket perceptual contrast compensation from the GFNT1 pack.
//   - Byte-bounded 4-way LRU glyph coverage cache with automatic arena wrap reset.

import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color

if_arch x86
    bits 64
end

// ============================================================================
// Public Constants
// ============================================================================

// Status / error codes
OK                  = 0
ERR_INVALID_ARG     = 1
ERR_BAD_PACK        = 2
ERR_CACHE_TOO_SMALL = 3
ERR_NOT_INITIALIZED = 4
ERR_INVALID_FACE    = 5

// Rayquaza 5-face typography indices
FACE_SANS_REGULAR   = 0             // Inter Regular (400)
FACE_SANS_MEDIUM    = 1             // Inter Medium (500)
FACE_SANS_SEMIBOLD  = 2             // Inter SemiBold (600)
FACE_SANS_BOLD      = 3             // Inter Bold (700)
FACE_MONO_REGULAR   = 4             // Roboto Mono Regular (400)
MAX_FACES           = 8

// Rendering & shaping flags (0 = grayscale AA default per elementary HIG)
FLAG_LCD_RGB        = 1 << 0        // opt-in 3x RGB LCD subpixel AA (opaque views only)
FLAG_NO_HINT        = 1 << 1        // disable vertical blue-zone & h-stem snapping
FLAG_NO_DARKEN      = 1 << 2        // disable optical horizontal stem darkening
FLAG_NO_KERN        = 1 << 3        // disable GPOS class-pair kerning
FLAG_FORCE_MSDF     = 1 << 4        // force Chlumsky MTSDF evaluator at any size
FLAG_TOP_Y          = 1 << 5        // treat base_y as top of line box (+ ascent)
FLAG_MONO_GRID      = 1 << 6        // center each glyph on fixed cell_w pixel grid

// Coverage mask storage modes
MODE_GRAY           = 0
MODE_LCD_RGB        = 1

// Caller-supplied cache buffer layout & minimum capacity
CACHE_SLOTS         = 2048
CACHE_MASK          = 2047
OFF_SLOTS           = 0             // 2048 * 32 = 65,536 B
OFF_SCRATCH         = 65536         // 16,384 B (pts_x[512], pts_y[512], sub_row[512])
OFF_DEFLATE_WS      = 81920         // 8,192 B (DEFLATE_SCRATCH_BYTES)
OFF_MSDF_CHUNK      = 90112         // 36,864 B (decompressed MTSDF chunk)
OFF_ARENA           = 126976        // glyph coverage mask arena start
MIN_CACHE_BYTES     = 192512        // OFF_ARENA + 65,536 B minimum cache size

// Internal rasterizer & format limits
MAX_RAST_COLS       = 384
MAX_RAST_ROWS       = 144
MAX_MSDF_DIM        = 384
MAX_PTS             = 512
MSDF_THRESHOLD_Q6   = 28 * 64
MSDF_CHUNK_CAP      = 36864

GFNT_MAGIC_LE       = 0x544E4647    // "GFNT"
GFNT_VERSION        = 1
GFNT_LUT_BYTES      = 6656          // 512 (S2L) + 4096 (L2S) + 2048 (CC)
GFNT_CC_OFFSET      = 4608          // offset of 8x256 perceptual contrast table inside LUT block

// ============================================================================
// Public & Internal Structs (layout=c with compile-time proofs)
// ============================================================================

// Scaled line metrics output (24 bytes, align 4)
struct LineMetrics, layout=c
    ascent_px:  i32                 // +0  rounded ascent in pixels
    descent_px: i32                 // +4  rounded positive descent depth in pixels
    line_h_px:  i32                 // +8  total line height (ascent + descent + gap)
    x_height:   i32                 // +12 rounded x-height in pixels
    cap_height: i32                 // +16 rounded cap-height in pixels
    mono_adv:   i32                 // +20 reference 'M' advance in pixels (>= 4)
end
assert LineMetrics.SIZE       == 24
assert LineMetrics.ALIGN      == 4
assert LineMetrics.ascent_px  == 0
assert LineMetrics.descent_px == 4
assert LineMetrics.line_h_px  == 8
assert LineMetrics.x_height   == 12
assert LineMetrics.cap_height == 16
assert LineMetrics.mono_adv   == 20

// Text draw & measure parameters (32 bytes, align 4)
struct DrawParams, layout=c
    face:    u32                    // +0  face index (0..num_faces-1)
    ppem_q6: u32                    // +4  font size in 26.6 pixels per em (e.g. 14 * 64)
    x_q6:    i32                    // +8  starting pen X in 26.6 subpixels
    base_y:  i32                    // +12 baseline Y (or line top if FLAG_TOP_Y)
    fg_argb: u32                    // +16 straight ARGB8888 text color
    flags:   u32                    // +20 bitmask of FLAG_*
    cell_w:  i32                    // +24 pixel cell width when FLAG_MONO_GRID is set
    _pad:    u32                    // +28 reserved (0)
end
assert DrawParams.SIZE    == 32
assert DrawParams.ALIGN   == 4
assert DrawParams.face    == 0
assert DrawParams.ppem_q6 == 4
assert DrawParams.x_q6    == 8
assert DrawParams.base_y  == 12
assert DrawParams.fg_argb == 16
assert DrawParams.flags   == 20
assert DrawParams.cell_w  == 24
assert DrawParams._pad    == 28

// Cache & rasterizer telemetry (24 bytes, align 4)
struct Stats, layout=c
    hits:          u32              // +0  coverage cache hits
    misses:        u32              // +4  coverage cache misses
    outline_rasts: u32              // +8  analytic outline rasterizations
    msdf_rasts:    u32              // +12 Chlumsky MTSDF evaluations
    resets:        u32              // +16 automatic arena wrap resets
    arena_used:    u32              // +20 current mask arena bytes used
end
assert Stats.SIZE          == 24
assert Stats.ALIGN         == 4
assert Stats.hits          == 0
assert Stats.misses        == 4
assert Stats.outline_rasts == 8
assert Stats.msdf_rasts    == 12
assert Stats.resets        == 16
assert Stats.arena_used    == 20

// Caller-owned FontService context (160 bytes, align 8)
struct Service, layout=c
    pack_ptr:      u64              // +0   *const u8 GFNT1 binary pack
    pack_len:      u64              // +8   pack byte length
    cache_ptr:     u64              // +16  *u8 caller-provided cache memory
    cache_cap:     u64              // +24  cache byte capacity (>= MIN_CACHE_BYTES)
    cc_ptr:        u64              // +32  *const u8 8x256 perceptual contrast LUT
    face_offs:     u32[8]           // +40  validated face offsets within pack_ptr
    face_lens:     u32[8]           // +72  validated face byte lengths
    valid:         u32              // +104 1 when initialized
    num_faces:     u32              // +108 number of faces in pack (1..8)
    arena_pos:     u32              // +112 current mask arena bump cursor
    arena_cap:     u32              // +116 mask arena byte capacity
    msdf_cur_face: u32              // +120 cached decompressed MTSDF chunk face
    msdf_cur_cid:  u32              // +124 cached decompressed MTSDF chunk index
    msdf_cur_len:  u32              // +128 cached decompressed MTSDF chunk raw length
    hits:          u32              // +132 cache hit counter
    misses:        u32              // +136 cache miss counter
    outline_rasts: u32              // +140 outline rasterization counter
    msdf_rasts:    u32              // +144 MTSDF evaluation counter
    resets:        u32              // +148 arena reset counter
    lru_clock:     u32              // +152 monotonic 4-way LRU timestamp
    _pad0:         u32              // +156 tail alignment padding
end
assert Service.SIZE          == 160
assert Service.ALIGN         == 8
assert Service.pack_ptr      == 0
assert Service.pack_len      == 8
assert Service.cache_ptr     == 16
assert Service.cache_cap     == 24
assert Service.cc_ptr        == 32
assert Service.face_offs     == 40
assert Service.face_lens     == 72
assert Service.valid         == 104
assert Service.num_faces     == 108
assert Service.arena_pos     == 112
assert Service.arena_cap     == 116
assert Service.msdf_cur_face == 120
assert Service.msdf_cur_cid  == 124
assert Service.msdf_cur_len  == 128
assert Service.hits          == 132
assert Service.misses        == 136
assert Service.outline_rasts == 140
assert Service.msdf_rasts    == 144
assert Service.resets        == 148
assert Service.lru_clock     == 152

// Internal glyph coverage cache slot (32 bytes, power-of-2 for fast shift indexing)
struct CacheSlot, layout=c
    key:      u64                   // +0  packed glyph/size/phase/mode/flags key
    mask_off: u32                   // +8  byte offset inside mask arena
    lru_tick: u32                   // +12 last-used monotonic tick
    w:        u16                   // +16 coverage width in pixels
    h:        u16                   // +18 coverage height in pixels
    bear_x:   i16                   // +20 horizontal bearing (px)
    bear_y:   i16                   // +22 vertical bearing from baseline upward (px)
    stride:   u16                   // +24 mask row stride in bytes (w or 3*w)
    mode:     u8                    // +26 MODE_GRAY or MODE_LCD_RGB
    valid:    u8                    // +27 1 if slot populated
    _pad:     u32                   // +28
end
assert CacheSlot.SIZE     == 32
assert CacheSlot.ALIGN    == 8
assert CacheSlot.key      == 0
assert CacheSlot.mask_off == 8
assert CacheSlot.lru_tick == 12
assert CacheSlot.w        == 16
assert CacheSlot.h        == 18
assert CacheSlot.bear_x   == 20
assert CacheSlot.bear_y   == 22
assert CacheSlot.stride   == 24
assert CacheSlot.mode     == 26
assert CacheSlot.valid    == 27

// Internal vertical blue-zone warp coordinates (32 bytes)
struct BlueZones, layout=c
    z0:  i32                        // +0  unhinted descent (26.6)
    z2:  i32                        // +4  unhinted x-height (26.6)
    z3:  i32                        // +8  unhinted cap-height (26.6)
    z4:  i32                        // +12 unhinted ascent (26.6)
    z0p: i32                        // +16 snapped descent (26.6)
    z2p: i32                        // +20 snapped x-height (26.6)
    z3p: i32                        // +24 snapped cap-height (26.6)
    z4p: i32                        // +28 snapped ascent (26.6)
end
assert BlueZones.SIZE == 32
assert BlueZones.z0   == 0
assert BlueZones.z2   == 4
assert BlueZones.z3   == 8
assert BlueZones.z4   == 12
assert BlueZones.z0p  == 16
assert BlueZones.z2p  == 20
assert BlueZones.z3p  == 24
assert BlueZones.z4p  == 28

// Internal signed-area cell grid descriptor (24 bytes)
struct AreaGrid, layout=c
    area:  u64                      // +0  *i32 per-cell trapezoidal area
    cover: u64                      // +8  *i32 per-cell coverage delta
    cols:  i32                      // +16 subpixel column count
    rows:  i32                      // +20 pixel row count
end
assert AreaGrid.SIZE  == 24
assert AreaGrid.area  == 0
assert AreaGrid.cover == 8
assert AreaGrid.cols  == 16
assert AreaGrid.rows  == 20

// Internal glyph rasterization request (40 bytes)
struct RastRequest, layout=c
    fb:       u64                   // +0  *const u8 validated face base
    face_len: u32                   // +8  validated face byte length
    face:     u32                   // +12 face index
    pgid:     u32                   // +16 packed glyph id
    ppem_q6:  u32                   // +20 font size in 26.6
    phase:    u32                   // +24 subpixel X phase (0..3)
    mode:     u32                   // +28 MODE_GRAY or MODE_LCD_RGB
    flags:    u32                   // +32 effective flags
    _pad:     u32                   // +36
end
assert RastRequest.SIZE     == 40
assert RastRequest.fb       == 0
assert RastRequest.face_len == 8
assert RastRequest.face     == 12
assert RastRequest.pgid     == 16
assert RastRequest.ppem_q6  == 20
assert RastRequest.phase    == 24
assert RastRequest.mode     == 28
assert RastRequest.flags    == 32

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract _clear_cache_slots
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _face_slice
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _decode_utf8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _cmap_lookup
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract _kern_lookup
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract _warp_y_q6
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract _area_add_cell
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _area_emit_row_seg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract _area_emit_line
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

contract _area_emit_quad
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 768
    stack_net 0
end

contract _arena_alloc
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract _raster_outline_to_slot
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1312
    stack_net 0
end

contract _ensure_msdf_chunk
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

contract _med3_u32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _raster_msdf_to_slot
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 768
    stack_net 0
end

contract _get_glyph_slot
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1536
    stack_net 0
end

contract _blit_glyph_linear
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

// Public API contracts

// init(service: *Service, pack_ptr: *const u8, pack_len: u64, cache_ptr: *u8, cache_cap: u64) -> err: u64
contract init
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

// reset_cache(service: *Service)
contract reset_cache
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// line_metrics(service: *Service, face: u32, ppem_q6: u32, out_metrics: *LineMetrics) -> err: u64
contract line_metrics
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

// measure_text(service: *Service, params: *DrawParams, text_ptr: *const u8, text_len: u64) -> width_q6: i32
contract measure_text
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end

// draw_text(service: *Service, surf: *blit.BlitSurface, params: *DrawParams, text_ptr: *const u8, text_len: u64) -> end_x_q6: i32
contract draw_text
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1792
    stack_net 0
end

// stats(service: *Service, out_stats: *Stats)
contract stats
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// _clear_cache_slots(arg0=service)
_clear_cache_slots:
    do
        let svc @ abi.arg0, slot_p @ abi.arg1, cnt @ abi.arg2
        let t0 @ abi.t0, t1 @ abi.t1

        slot_p = mem64[svc + Service.cache_ptr]
        if slot_p == 0 then
            ret
        end
        movi @cnt, CACHE_SLOTS
        t0 = 0
        while cnt ~= 0 do
            mem64[slot_p + CacheSlot.key] = t0
            mem8[slot_p + CacheSlot.valid] = t0:32
            mem32[slot_p + CacheSlot.lru_tick] = t0:32
            slot_p += CacheSlot.SIZE
            cnt -= 1
        end
        mem32[svc + Service.arena_pos] = t0:32
        mem32[svc + Service.lru_clock] = t0:32
        movi @t1, 0xFFFFFFFF
        mem32[svc + Service.msdf_cur_face] = t1:32
        mem32[svc + Service.msdf_cur_cid] = t1:32
        mem32[svc + Service.msdf_cur_len] = t0:32
        ret
    end

// _face_slice(arg0=service, arg1=face) -> (ret0=fb, ret1=face_len)
_face_slice:
    do
        let svc @ abi.arg0, face @ abi.arg1
        let r_fb @ abi.ret0, r_len @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        face:32 := face:32
        t0:32 = mem32[svc + Service.num_faces]
        if face >=u t0 then
            face = 0
        end

        // Load validated face_offs[face] and face_lens[face]
        t0 := svc
        t0 += Service.face_offs
        t1:32 = mem32[t0 + face * 4]

        t0 := svc
        t0 += Service.face_lens
        t0:32 = mem32[t0 + face * 4]

        // Compute fb = pack_ptr + face_off (assign ret0/ret1 safely across x64/arm64)
        face = mem64[svc + Service.pack_ptr]
        face += t1
        r_fb := face
        r_len := t0
        ret
    end

// _decode_utf8(arg0=ptr, arg1=pos, arg2=len) -> (ret0=cp, ret1=adv)
_decode_utf8:
    do
        let s_ptr @ abi.arg0, pos @ abi.arg1, len @ abi.arg2
        let lead @ abi.arg3, cp @ abi.arg4
        let r_cp @ abi.ret0, r_adv @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        t0 := s_ptr
        t0 += pos
        lead = mem8[t0]
        if lead <u 0x80 then
            r_cp := lead
            r_adv = 1
            ret
        end

        // 2-byte UTF-8: 110xxxxx 10xxxxxx
        t1 := lead
        t1 &= 0xE0
        if t1 == 0xC0 then
            t1 := pos
            t1 += 1
            if t1 <u len then
                t1 = mem8[t0 + 1]
                cp := t1
                cp &= 0xC0
                if cp == 0x80 then
                    cp := lead
                    cp &= 0x1F
                    cp <<= 6
                    t1 &= 0x3F
                    cp |= t1
                    if cp >=u 0x80 then
                        r_cp := cp
                        r_adv = 2
                        ret
                    end
                end
            end
            movi @r_cp, 0xFFFD
            r_adv = 1
            ret
        end

        // 3-byte UTF-8: 1110xxxx 10xxxxxx 10xxxxxx
        t1 := lead
        t1 &= 0xF0
        if t1 == 0xE0 then
            t1 := pos
            t1 += 2
            if t1 <u len then
                cp = mem8[t0 + 1]
                t1 := cp
                t1 &= 0xC0
                if t1 == 0x80 then
                    t1 = mem8[t0 + 2]
                    lead &= 0x0F
                    lead <<= 12
                    cp &= 0x3F
                    cp <<= 6
                    lead |= cp
                    cp := t1
                    cp &= 0xC0
                    if cp == 0x80 then
                        t1 &= 0x3F
                        lead |= t1
                        if lead >=u 0x800 then
                            r_cp := lead
                            r_adv = 3
                            ret
                        end
                    end
                end
            end
            movi @r_cp, 0xFFFD
            r_adv = 1
            ret
        end

        // 4-byte UTF-8: 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx
        t1 := lead
        t1 &= 0xF8
        if t1 == 0xF0 then
            t1 := pos
            t1 += 3
            if t1 <u len then
                cp = mem8[t0 + 1]
                t1 := cp
                t1 &= 0xC0
                if t1 == 0x80 then
                    lead &= 0x07
                    lead <<= 18
                    cp &= 0x3F
                    cp <<= 12
                    lead |= cp
                    cp = mem8[t0 + 2]
                    t1 := cp
                    t1 &= 0xC0
                    if t1 == 0x80 then
                        cp &= 0x3F
                        cp <<= 6
                        lead |= cp
                        cp = mem8[t0 + 3]
                        t1 := cp
                        t1 &= 0xC0
                        if t1 == 0x80 then
                            cp &= 0x3F
                            lead |= cp
                            movi @t1, 0x10000
                            if lead >=u t1 then
                                movi @t1, 0x10FFFF
                                if lead <=u t1 then
                                    r_cp := lead
                                    r_adv = 4
                                    ret
                                end
                            end
                        end
                    end
                end
            end
        end

        movi @r_cp, 0xFFFD
        r_adv = 1
        ret
    end

// _cmap_lookup(arg0=fb, arg1=cp) -> ret0=pgid (clamped < num_g, else 0)
_cmap_lookup:
    do
        let fb_in @ abi.arg0, cp_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, mid @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let fb @ abi.s0, cp @ abi.s1, cmap_off @ abi.s2, num_g @ abi.s3, lo @ abi.s4, hi @ abi.s5

            fb := fb_in
            cp:32 := cp_in:32

            a0 := fb
            a1 = 20
            invoke math.read_le16_u
            num_g := res

            a0 := fb
            a1 = 32
            invoke math.read_le32_u
            cmap_off := res

            if cp <u 256 then
                a0 := fb
                a1 := cp
                a1 <<= 1
                a1 += cmap_off
                invoke math.read_le16_u
                if res >=u num_g then
                    res = 0
                end
                goto .done
            end

            // Extended sorted table: u16 ext_cnt at cmap_off+512, entries {u32 cp, u16 pgid, u16 pad} at cmap_off+516
            a0 := fb
            a1 := cmap_off
            a1 += 512
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end

            lo = 0
            hi := res
            hi -= 1
            cmap_off += 516

            while lo <=s hi do
                mid := lo
                mid += hi
                mid >>>= 1
                a0 := fb
                a1 := mid
                a1 <<= 3
                a1 += cmap_off
                invoke math.read_le32_u
                if cp == res then
                    a0 := fb
                    a1 := mid
                    a1 <<= 3
                    a1 += cmap_off
                    a1 += 4
                    invoke math.read_le16_u
                    if res >=u num_g then
                        res = 0
                    end
                    goto .done
                elseif cp <u res then
                    hi := mid
                    hi -= 1
                else
                    lo := mid
                    lo += 1
                end
            end

            res = 0
        .done:
        end
        ret
    end

// _kern_lookup(arg0=fb, arg1=g1, arg2=g2) -> ret0=kern_fu (sign-extended i64)
_kern_lookup:
    do
        let fb_in @ abi.arg0, g1_in @ abi.arg1, g2_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let fb @ abi.s0, g1 @ abi.s1, g2 @ abi.s2, num_g @ abi.s3, nL @ abi.s4, nR @ abi.s5

            fb := fb_in
            g1:32 := g1_in:32
            g2:32 := g2_in:32

            a0 := fb
            a1 = 20
            invoke math.read_le16_u
            num_g := res
            if g1 >=u num_g then
                res = 0
                goto .done
            end
            if g2 >=u num_g then
                res = 0
                goto .done
            end

            a0 := fb
            a1 = 26
            invoke math.read_le16_u
            nL := res
            if nL <=u 1 then
                res = 0
                goto .done
            end

            a0 := fb
            a1 = 28
            invoke math.read_le16_u
            nR := res
            if nR <=u 1 then
                res = 0
                goto .done
            end

            a0 := fb
            a1 = 40
            invoke math.read_le32_u
            // Save kern_off in a2 before touching a0 (a0 overlaps res on aapcs64)
            t1 := res
            // c_stride = (num_g + 3) & ~3
            t0 := num_g
            t0 += 3
            t0 >>= 2
            t0 <<= 2

            // cL = fb[kern_off + g1], cR = fb[kern_off + c_stride + g2]
            a1 := fb
            a1 += t1
            a0 := a1
            a0 += g1
            g1 = mem8[a0]
            if g1 >=u nL then
                res = 0
                goto .done
            end

            a0 := a1
            a0 += t0
            a0 += g2
            g2 = mem8[a0]
            if g2 >=u nR then
                res = 0
                goto .done
            end

            // mat_off = kern_off + 2 * c_stride + ((cL * nR + cR) * 2)
            a1 := g1
            a1 *= nR
            a1 += g2
            a1 <<= 1
            a1 += t1
            t0 <<= 1
            a1 += t0
            a0 := fb
            invoke math.read_le16_s
        .done:
        end
        ret
    end

// _warp_y_q6(arg0=y_q6, arg1=zones) -> ret0=warped_y_q6 (sign-extended i64)
_warp_y_q6:
    do
        let y_in @ abi.arg0, zn_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            let y @ abi.s0, zn @ abi.s1, z_lo @ abi.s2, zp_lo @ abi.s3

            y := y_in
            y <<= 32
            y >>>= 32
            zn := zn_in

            if y <=s 0 then
                z_lo:32 = mem32[zn + BlueZones.z0]
                z_lo <<= 32
                z_lo >>>= 32
                if z_lo >=s 0 then
                    res := y
                    goto .done
                end
                zp_lo:32 = mem32[zn + BlueZones.z0p]
                zp_lo <<= 32
                zp_lo >>>= 32
                if y >=s z_lo then
                    a0 := y
                    a0 *= zp_lo
                    t0 := z_lo
                    t0 >>>= 1
                    a0 += t0
                    a1 := z_lo
                    invoke math.divide_signed_64
                    goto .done
                end
                res := y
                res -= z_lo
                res += zp_lo
                goto .done
            end

            z_lo:32 = mem32[zn + BlueZones.z2]
            z_lo <<= 32
            z_lo >>>= 32
            if y <=s z_lo then
                if z_lo <=s 0 then
                    res := y
                    goto .done
                end
                zp_lo:32 = mem32[zn + BlueZones.z2p]
                zp_lo <<= 32
                zp_lo >>>= 32
                a0 := y
                a0 *= zp_lo
                t0 := z_lo
                t0 >>>= 1
                a0 += t0
                a1 := z_lo
                invoke math.divide_signed_64
                goto .done
            end

            t0:32 = mem32[zn + BlueZones.z3]
            t0 <<= 32
            t0 >>>= 32
            if y <=s t0 then
                // z_lo = z2, t0 = z3
                zp_lo:32 = mem32[zn + BlueZones.z2p]
                zp_lo <<= 32
                zp_lo >>>= 32
                a1 := t0
                a1 -= z_lo
                if a1 <=s 0 then
                    res := y
                    res -= z_lo
                    res += zp_lo
                    goto .done
                end
                t1:32 = mem32[zn + BlueZones.z3p]
                t1 <<= 32
                t1 >>>= 32
                t1 -= zp_lo
                a0 := y
                a0 -= z_lo
                a0 *= t1
                t0 := a1
                t0 >>>= 1
                a0 += t0
                invoke math.divide_signed_64
                res += zp_lo
                goto .done
            end

            // z3 < y <= z4
            z_lo := t0
            t0:32 = mem32[zn + BlueZones.z4]
            t0 <<= 32
            t0 >>>= 32
            if y <=s t0 then
                zp_lo:32 = mem32[zn + BlueZones.z3p]
                zp_lo <<= 32
                zp_lo >>>= 32
                a1 := t0
                a1 -= z_lo
                if a1 <=s 0 then
                    res := y
                    res -= z_lo
                    res += zp_lo
                    goto .done
                end
                t1:32 = mem32[zn + BlueZones.z4p]
                t1 <<= 32
                t1 >>>= 32
                t1 -= zp_lo
                a0 := y
                a0 -= z_lo
                a0 *= t1
                t0 := a1
                t0 >>>= 1
                a0 += t0
                invoke math.divide_signed_64
                res += zp_lo
                goto .done
            end

            // y > z4
            zp_lo:32 = mem32[zn + BlueZones.z4p]
            zp_lo <<= 32
            zp_lo >>>= 32
            res := y
            res -= t0
            res += zp_lo
        .done:
        end
        ret
    end

// _area_add_cell(arg0=grid, arg1=roff, arg2=ix, arg3=fx_sum, arg4=cdy)
_area_add_cell:
    do
        let grid @ abi.arg0, roff @ abi.arg1, ix @ abi.arg2, fx_sum @ abi.arg3, cdy @ abi.arg4
        let t0 @ abi.t0, t1 @ abi.t1

        cdy <<= 32
        cdy >>>= 32
        if cdy == 0 then
            ret
        end
        roff <<= 32
        roff >>>= 32
        ix <<= 32
        ix >>>= 32

        if ix <s 0 then
            t0 = mem64[grid + AreaGrid.cover]
            t1:32 = mem32[t0 + roff * 4]
            t1 <<= 32
            t1 >>>= 32
            t1 += cdy
            mem32[t0 + roff * 4] = t1:32
            ret
        end

        t0:32 = mem32[grid + AreaGrid.cols]
        t0 <<= 32
        t0 >>>= 32
        if ix >=s t0 then
            ret
        end

        // idx = roff + ix
        roff += ix
        fx_sum <<= 32
        fx_sum >>>= 32

        // area[idx] += cdy * (128 - fx_sum)
        t1 = 128
        t1 -= fx_sum
        t1 *= cdy
        t0 = mem64[grid + AreaGrid.area]
        ix:32 = mem32[t0 + roff * 4]
        ix <<= 32
        ix >>>= 32
        ix += t1
        mem32[t0 + roff * 4] = ix:32

        // cover[idx] += cdy
        t0 = mem64[grid + AreaGrid.cover]
        ix:32 = mem32[t0 + roff * 4]
        ix <<= 32
        ix >>>= 32
        ix += cdy
        mem32[t0 + roff * 4] = ix:32
        ret
    end

// _area_emit_row_seg(arg0=grid, arg1=row, arg2=sx0, arg3=sy0, arg4=sx1, arg5=sy1)
_area_emit_row_seg:
    do
        let g_in @ abi.arg0, row_in @ abi.arg1, sx0_in @ abi.arg2, sy0_in @ abi.arg3, sx1_in @ abi.arg4, sy1_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Sign-extend sy0, sy1 and early out if dy == 0
        sy0_in <<= 32
        sy0_in >>>= 32
        sy1_in <<= 32
        sy1_in >>>= 32
        t0 := sy1_in
        t0 -= sy0_in
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(grid: u64, roff: u64, sx0: u64, sy0: u64, sx1: u64, sy1: u64, dx: u64, dy: u64, c1: u64, step: u64), align 16
            let col @ abi.s0, cur_x @ abi.s1, cur_y @ abi.s2, edge_x @ abi.s3, fx_end @ abi.s4, c1_r @ abi.s5

            mem64[stack + frame.grid] = g_in
            row_in <<= 32
            row_in >>>= 32
            sx0_in <<= 32
            sx0_in >>>= 32
            sx1_in <<= 32
            sx1_in >>>= 32

            mem64[stack + frame.sx0] = sx0_in
            mem64[stack + frame.sy0] = sy0_in
            mem64[stack + frame.sx1] = sx1_in
            mem64[stack + frame.sy1] = sy1_in
            mem64[stack + frame.dy] = t0

            // roff = row * (grid.cols + 1)
            t1:32 = mem32[g_in + AreaGrid.cols]
            t1 <<= 32
            t1 >>>= 32
            t1 += 1
            t1 *= row_in
            mem64[stack + frame.roff] = t1

            col := sx0_in
            col >>>= 6
            c1_r := sx1_in
            c1_r >>>= 6
            if col == c1_r then
                // Single column: fx_sum = (sx0 - (c0<<6)) + (sx1 - (c1<<6))
                t0 := col
                t0 <<= 6
                a3 := sx0_in
                a3 -= t0
                a4 := sx1_in
                a4 -= t0
                a3 += a4
                a0 := g_in
                a1 := t1
                a2 := col
                a4 = mem64[stack + frame.dy]
                invoke _area_add_cell
                goto .done
            end

            t0 := sx1_in
            t0 -= sx0_in
            mem64[stack + frame.dx] = t0
            t1 = 1
            if t0 <s 0 then
                t1 = -1
            end
            mem64[stack + frame.step] = t1
            mem64[stack + frame.c1] = c1_r

            cur_x := sx0_in
            cur_y := sy0_in

            while col ~= c1_r do
                t0 = mem64[stack + frame.step]
                if t0 >s 0 then
                    edge_x := col
                    edge_x += 1
                    edge_x <<= 6
                    fx_end = 64
                else
                    edge_x := col
                    edge_x <<= 6
                    fx_end = 0
                end

                // ny = sy0 + ((edge_x - sx0) * dy) / dx
                a0 := edge_x
                t0 = mem64[stack + frame.sx0]
                a0 -= t0
                t0 = mem64[stack + frame.dy]
                a0 *= t0
                a1 = mem64[stack + frame.dx]
                invoke math.divide_signed_64
                t0 = mem64[stack + frame.sy0]
                res += t0

                // Emit cell for [cur_x..edge_x], [cur_y..ny]
                a4 := res
                a4 -= cur_y
                t0 := col
                t0 <<= 6
                a3 := cur_x
                a3 -= t0
                a3 += fx_end
                cur_x := edge_x
                cur_y := res
                a0 = mem64[stack + frame.grid]
                a1 = mem64[stack + frame.roff]
                a2 := col
                invoke _area_add_cell

                t0 = mem64[stack + frame.step]
                col += t0
            end

            // Final column c1
            t0 := c1_r
            t0 <<= 6
            a3 := cur_x
            a3 -= t0
            t1 = mem64[stack + frame.sx1]
            t1 -= t0
            a3 += t1
            a4 = mem64[stack + frame.sy1]
            a4 -= cur_y
            a0 = mem64[stack + frame.grid]
            a1 = mem64[stack + frame.roff]
            a2 := c1_r
            invoke _area_add_cell
        .done:
        end
        ret
    end

// _area_emit_line(arg0=grid, arg1=x0, arg2=y0, arg3=x1, arg4=y1)
_area_emit_line:
    do
        let g_in @ abi.arg0, x0_in @ abi.arg1, y0_in @ abi.arg2, x1_in @ abi.arg3, y1_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        y0_in <<= 32
        y0_in >>>= 32
        y1_in <<= 32
        y1_in >>>= 32
        if y0_in == y1_in then
            ret
        end

        // Vertical culling against [0, rows << 6]
        if y0_in <=s 0 then
            if y1_in <=s 0 then
                ret
            end
        end
        t0:32 = mem32[g_in + AreaGrid.rows]
        t0 <<= 32
        t0 >>>= 32
        t1 := t0
        t1 <<= 6
        if y0_in >=s t1 then
            if y1_in >=s t1 then
                ret
            end
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(grid: u64, rows: u64, x0: u64, y0: u64, x1: u64, y1: u64, dx: u64, dy: u64, step: u64), align 16
            let row @ abi.s0, r1_r @ abi.s1, cur_x @ abi.s2, cur_y @ abi.s3, edge_y @ abi.s4, nx_r @ abi.s5

            mem64[stack + frame.grid] = g_in
            mem64[stack + frame.rows] = t0
            x0_in <<= 32
            x0_in >>>= 32
            x1_in <<= 32
            x1_in >>>= 32
            mem64[stack + frame.x0] = x0_in
            mem64[stack + frame.y0] = y0_in
            mem64[stack + frame.x1] = x1_in
            mem64[stack + frame.y1] = y1_in

            row := y0_in
            row >>>= 6
            r1_r := y1_in
            r1_r >>>= 6
            if row == r1_r then
                if row >=s 0 then
                    if row <s t0 then
                        a0 = mem64[stack + frame.grid]
                        a1 := row
                        a2 = mem64[stack + frame.x0]
                        a3 = mem64[stack + frame.y0]
                        a4 = mem64[stack + frame.x1]
                        a5 = mem64[stack + frame.y1]
                        invoke _area_emit_row_seg
                    end
                end
                goto .done
            end

            t0 := x1_in
            t0 -= x0_in
            mem64[stack + frame.dx] = t0
            t0 := y1_in
            t0 -= y0_in
            mem64[stack + frame.dy] = t0
            t1 = 1
            if t0 <s 0 then
                t1 = -1
            end
            mem64[stack + frame.step] = t1

            cur_x := x0_in
            cur_y := y0_in

            while row ~= r1_r do
                t0 = mem64[stack + frame.step]
                if t0 >s 0 then
                    edge_y := row
                    edge_y += 1
                    edge_y <<= 6
                else
                    edge_y := row
                    edge_y <<= 6
                end

                // nx = x0 + ((edge_y - y0) * dx) / dy
                a0 := edge_y
                t0 = mem64[stack + frame.y0]
                a0 -= t0
                t0 = mem64[stack + frame.dx]
                a0 *= t0
                a1 = mem64[stack + frame.dy]
                invoke math.divide_signed_64
                t0 = mem64[stack + frame.x0]
                nx_r := res
                nx_r += t0

                if row >=s 0 then
                    t0 = mem64[stack + frame.rows]
                    if row <s t0 then
                        a0 = mem64[stack + frame.grid]
                        a1 := row
                        a2 := cur_x
                        a3 := cur_y
                        a4 := nx_r
                        a5 := edge_y
                        invoke _area_emit_row_seg
                    end
                end

                cur_x := nx_r
                cur_y := edge_y
                t0 = mem64[stack + frame.step]
                row += t0
            end

            if r1_r >=s 0 then
                t0 = mem64[stack + frame.rows]
                if r1_r <s t0 then
                    a0 = mem64[stack + frame.grid]
                    a1 := r1_r
                    a2 := cur_x
                    a3 := cur_y
                    a4 = mem64[stack + frame.x1]
                    a5 = mem64[stack + frame.y1]
                    invoke _area_emit_row_seg
                end
            end
        .done:
        end
        ret
    end

// _area_emit_quad(arg0=grid, arg1=x0, arg2=y0, arg3=cx, arg4=cy, arg5=x1_y1_packed)
_area_emit_quad:
    do
        let g_in @ abi.arg0, x0_in @ abi.arg1, y0_in @ abi.arg2, cx_in @ abi.arg3, cy_in @ abi.arg4, xy1_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(grid: u64, x0: u64, y0: u64, cx: u64, cy: u64, x1: u64, y1: u64, n: u64, n2: u64, half_n2: u64, nx: u64), align 16
            let k @ abi.s0, px @ abi.s1, py @ abi.s2, wt0 @ abi.s3, wt1 @ abi.s4, wt2 @ abi.s5

            mem64[stack + frame.grid] = g_in
            x0_in <<= 32
            x0_in >>>= 32
            y0_in <<= 32
            y0_in >>>= 32
            cx_in <<= 32
            cx_in >>>= 32
            cy_in <<= 32
            cy_in >>>= 32
            mem64[stack + frame.x0] = x0_in
            mem64[stack + frame.y0] = y0_in
            mem64[stack + frame.cx] = cx_in
            mem64[stack + frame.cy] = cy_in

            t0 := xy1_in
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.x1] = t0

            t1 := xy1_in
            t1 >>>= 32
            mem64[stack + frame.y1] = t1

            // Curvature deviation dev = |x0 - 2*cx + x1| + |y0 - 2*cy + y1|
            px := x0_in
            px -= cx_in
            px -= cx_in
            px += t0
            if px <s 0 then
                px = -px
            end

            py := y0_in
            py -= cy_in
            py -= cy_in
            py += t1
            if py <s 0 then
                py = -py
            end

            px += py
            k = 2
            if px >u 4 then
                a0 := px
                invoke math.isqrt_32
                k := res
                k += 1
                if k <s 2 then
                    k = 2
                end
                if k >s 16 then
                    k = 16
                end
            end

            mem64[stack + frame.n] = k
            t0 := k
            t0 *= k
            mem64[stack + frame.n2] = t0
            t0 >>= 1
            mem64[stack + frame.half_n2] = t0

            px = mem64[stack + frame.x0]
            py = mem64[stack + frame.y0]
            k = 1
            t0 = mem64[stack + frame.n]
            while k <s t0 do
                // nk = n - k, wt0 = nk*nk, wt1 = 2*nk*k, wt2 = k*k
                t0 -= k
                wt0 := t0
                wt0 *= t0
                wt1 := t0
                wt1 *= k
                wt1 <<= 1
                wt2 := k
                wt2 *= k

                // nx = (wt0*x0 + wt1*cx + wt2*x1 + half_n2) / n2
                a0 = mem64[stack + frame.x0]
                a0 *= wt0
                t0 = mem64[stack + frame.cx]
                t0 *= wt1
                a0 += t0
                t0 = mem64[stack + frame.x1]
                t0 *= wt2
                a0 += t0
                t0 = mem64[stack + frame.half_n2]
                a0 += t0
                a1 = mem64[stack + frame.n2]
                invoke math.divide_signed_64
                mem64[stack + frame.nx] = res

                // ny = (wt0*y0 + wt1*cy + wt2*y1 + half_n2) / n2
                a0 = mem64[stack + frame.y0]
                a0 *= wt0
                t0 = mem64[stack + frame.cy]
                t0 *= wt1
                a0 += t0
                t0 = mem64[stack + frame.y1]
                t0 *= wt2
                a0 += t0
                t0 = mem64[stack + frame.half_n2]
                a0 += t0
                a1 = mem64[stack + frame.n2]
                invoke math.divide_signed_64

                a4 := res
                a0 = mem64[stack + frame.grid]
                a1 := px
                a2 := py
                a3 = mem64[stack + frame.nx]
                px := a3
                py := a4
                invoke _area_emit_line

                k += 1
                t0 = mem64[stack + frame.n]
            end

            a0 = mem64[stack + frame.grid]
            a1 := px
            a2 := py
            a3 = mem64[stack + frame.x1]
            a4 = mem64[stack + frame.y1]
            invoke _area_emit_line
        end
        ret
    end

// _arena_alloc(arg0=service, arg1=nbytes) -> ret0=off (0xFFFFFFFF if > arena_cap)
_arena_alloc:
    do
        let svc_in @ abi.arg0, nb_in @ abi.arg1
        let a0 @ abi.arg0
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, align 16
            let svc @ abi.s0, aligned @ abi.s1

            svc := svc_in
            aligned:32 := nb_in:32
            aligned += 3
            aligned >>= 2
            aligned <<= 2

            t0:32 = mem32[svc + Service.arena_cap]
            if aligned >u t0 then
                movi @res, 0xFFFFFFFF
                goto .done
            end

            t1:32 = mem32[svc + Service.arena_pos]
            t1 += aligned
            if t1 >u t0 then
                a0 := svc
                invoke _clear_cache_slots
                t0:32 = mem32[svc + Service.resets]
                t0 += 1
                mem32[svc + Service.resets] = t0:32
            end

            res:32 = mem32[svc + Service.arena_pos]
            t0 := res
            t0 += aligned
            mem32[svc + Service.arena_pos] = t0:32
        .done:
        end
        ret
    end

// _raster_outline_to_slot(arg0=service, arg1=req, arg2=slot) -> ret0=ok (1=ok, 0=failed/fallback)
_raster_outline_to_slot:
    do
        let svc_in @ abi.arg0, req_in @ abi.arg1, slot_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(zones: u8[32], grid: u8[24], hs0_fu: u8[12], hs1_fu: u8[12], hs0p: u8[12], hs1p: u8[12], svc: u64, req: u64, slot: u64, fb: u64, face_len: u64, out_base: u64, ncont: u64, npts: u64, nhst: u64, s16: u64, do_hint: u64, hs_cnt: u64, dark_q6: u64, phase_q6: u64, mode: u64, pts_x: u64, pts_y: u64, sub_row: u64, end_pts_off: u64, verts_off: u64, flg_off: u64, min_x: u64, max_x: u64, min_y: u64, max_y: u64, px0: u64, py_top: u64, out_w: u64, out_h: u64, cols: u64, stride_b: u64, mask_off: u64, mask_aligned: u64, area_buf: u64, cover_buf: u64, ci: u64, c_start: u64, c_end: u64, st_x: u64, st_y: u64, ox_p: u64, oy_p: u64, has_off: u64, lim: u64, dst_mask: u64), align 16
            let r_idx @ abi.s0, r_x @ abi.s1, r_y @ abi.s2, r_acc @ abi.s3, r_p0 @ abi.s4, r_p1 @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.req] = req_in
            mem64[stack + frame.slot] = slot_in

            r_p0 = mem64[req_in + RastRequest.fb]
            mem64[stack + frame.fb] = r_p0
            t0:32 = mem32[req_in + RastRequest.face_len]
            mem64[stack + frame.face_len] = t0
            t0:32 = mem32[req_in + RastRequest.mode]
            mem64[stack + frame.mode] = t0

            // Read metrics_off + pgid * 32 + 12 (outline_rel)
            a0 := r_p0
            a1 = 36
            invoke math.read_le32_u
            a1 := res
            t1 = mem64[stack + frame.req]
            t0:32 = mem32[t1 + RastRequest.pgid]
            t0 <<= 5
            a1 += t0
            a1 += 12
            a0 := r_p0
            invoke math.read_le32_u

            movi @t0, 0xFFFFFFFF
            if res == t0 then
                // Empty glyph (e.g. space)
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                mem32[a0 + CacheSlot.mask_off] = t0:32
                t1 = mem64[stack + frame.mode]
                mem8[a0 + CacheSlot.mode] = t1:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            r_p1 := res

            // out_base = outline_off + outline_rel (bounds-checked against face_len!)
            a0 := r_p0
            a1 = 44
            invoke math.read_le32_u
            res += r_p1
            mem64[stack + frame.out_base] = res
            t0 := res
            t0 += 8
            t1 = mem64[stack + frame.face_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end

            // Read ncont, npts, nhst
            a1 := res
            a0 := r_p0
            invoke math.read_le16_u
            mem64[stack + frame.ncont] = res

            a0 := r_p0
            a1 = mem64[stack + frame.out_base]
            a1 += 2
            invoke math.read_le16_u
            mem64[stack + frame.npts] = res

            a0 := r_p0
            a1 = mem64[stack + frame.out_base]
            a1 += 4
            invoke math.read_le16_u
            t0 := res
            if t0 >u 3 then
                t0 = 3
            end
            mem64[stack + frame.nhst] = t0

            // Validate full outline record fits inside face_len:
            // end = out_base + 8 + raw_nhst*4 + ncont*2 + npts*9
            t1 := res
            t1 <<= 2
            t1 += 8
            r_idx = mem64[stack + frame.ncont]
            if r_idx == 0 then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            r_x = mem64[stack + frame.npts]
            if r_x == 0 then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            if r_x >u MAX_PTS then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end

            // Compute exact record offsets (using raw nhst from header for offsets!)
            a0 = mem64[stack + frame.out_base]
            a0 += t1
            mem64[stack + frame.end_pts_off] = a0
            t0 := r_idx
            t0 <<= 1
            a0 += t0
            mem64[stack + frame.verts_off] = a0
            t0 := r_x
            t0 <<= 3
            a0 += t0
            mem64[stack + frame.flg_off] = a0
            a0 += r_x
            t1 = mem64[stack + frame.face_len]
            if a0 >u t1 then
                res = 0
                goto .done
            end

            // s16 = (ppem_q6 << 16) / upem
            a0 := r_p0
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            a1 := res
            t0 = mem64[stack + frame.req]
            a0:32 = mem32[t0 + RastRequest.ppem_q6]
            a0 <<= 16
            invoke math.divide_unsigned_64
            mem64[stack + frame.s16] = res
            r_p1 := res

            // Vertical blue-zone light hinting (DirectWrite natural-symmetric when ppem <= 26)
            t0 = 0
            a3 = mem64[stack + frame.req]
            t1:32 = mem32[a3 + RastRequest.flags]
            a0 := t1
            a0 &= FLAG_NO_HINT
            if a0 == 0 then
                a1:32 = mem32[a3 + RastRequest.ppem_q6]
                movi @a2, 26 * 64
                if a1 <=u a2 then
                    t0 = 1
                end
            end
            mem64[stack + frame.do_hint] = t0

            // Build BlueZones struct on stack
            addr_stack @r_acc, frame.zones
            a0 := r_p0
            a1 = 10                 // descent
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z0] = res:32
            mem32[r_acc + BlueZones.z0p] = res:32

            a0 := r_p0
            a1 = 14                 // x_height
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z2] = res:32
            mem32[r_acc + BlueZones.z2p] = res:32

            a0 := r_p0
            a1 = 16                 // cap_height
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z3] = res:32
            mem32[r_acc + BlueZones.z3p] = res:32

            a0 := r_p0
            a1 = 8                  // ascent
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z4] = res:32
            mem32[r_acc + BlueZones.z4p] = res:32

            t0 = mem64[stack + frame.do_hint]
            if t0 ~= 0 then
                // z0p = (z0 + 32) & ~63
                t0:32 = mem32[r_acc + BlueZones.z0]
                t0 <<= 32
                t0 >>>= 32
                t0 += 32
                t0 >>>= 6
                t0 <<= 6
                mem32[r_acc + BlueZones.z0p] = t0:32

                // z2p = max(64, (z2 + 40) & ~63)
                t0:32 = mem32[r_acc + BlueZones.z2]
                t0 <<= 32
                t0 >>>= 32
                t0 += 40
                t0 >>>= 6
                t0 <<= 6
                if t0 <s 64 then
                    t0 = 64
                end
                mem32[r_acc + BlueZones.z2p] = t0:32
                r_x := t0

                // z3p = max(z2p + 64, (z3 + 32) & ~63)
                t0:32 = mem32[r_acc + BlueZones.z3]
                t0 <<= 32
                t0 >>>= 32
                t0 += 32
                t0 >>>= 6
                t0 <<= 6
                r_x += 64
                if t0 <s r_x then
                    t0 := r_x
                end
                mem32[r_acc + BlueZones.z3p] = t0:32
                r_x := t0

                // z4p = max(z3p, (z4 + 32) & ~63)
                t0:32 = mem32[r_acc + BlueZones.z4]
                t0 <<= 32
                t0 >>>= 32
                t0 += 32
                t0 >>>= 6
                t0 <<= 6
                if t0 <s r_x then
                    t0 := r_x
                end
                mem32[r_acc + BlueZones.z4p] = t0:32
            end

            // Snap up to 3 interior horizontal stems
            t0 = 0
            mem64[stack + frame.hs_cnt] = t0
            t1 = mem64[stack + frame.do_hint]
            if t1 ~= 0 then
                r_idx = 0
                while t0 == t0 do
                    t0 = mem64[stack + frame.nhst]
                    if r_idx >=u t0 then
                        break
                    end
                    // Read y0_f, y1_f at out_base + 8 + r_idx*4
                    a0 := r_p0
                    a1 = mem64[stack + frame.out_base]
                    a1 += 8
                    t0 := r_idx
                    t0 <<= 2
                    a1 += t0
                    invoke math.read_le16_s
                    r_x := res
                    addr_stack @t1, frame.hs0_fu
                    mem32[t1 + r_idx * 4] = r_x:32

                    a0 := r_p0
                    a1 = mem64[stack + frame.out_base]
                    a1 += 10
                    t0 := r_idx
                    t0 <<= 2
                    a1 += t0
                    invoke math.read_le16_s
                    r_y := res
                    addr_stack @t1, frame.hs1_fu
                    mem32[t1 + r_idx * 4] = r_y:32

                    // hb = _warp_y_q6((y0_f * s16) >>> 16, &zones)
                    a0 := r_x
                    a0 *= r_p1
                    a0 >>>= 16
                    addr_stack @a1, frame.zones
                    invoke _warp_y_q6
                    r_x := res

                    // ht = _warp_y_q6((y1_f * s16) >>> 16, &zones)
                    a0 := r_y
                    a0 *= r_p1
                    a0 >>>= 16
                    addr_stack @a1, frame.zones
                    invoke _warp_y_q6
                    r_y := res

                    // hwp = max(64, (ht - hb + 32) & ~63)
                    t0 := r_y
                    t0 -= r_x
                    t0 += 32
                    t0 >>>= 6
                    t0 <<= 6
                    if t0 <s 64 then
                        t0 = 64
                    end
                    // hs0p = (hb + 32) & ~63, hs1p = hs0p + hwp
                    r_x += 32
                    r_x >>>= 6
                    r_x <<= 6
                    addr_stack @t1, frame.hs0p
                    mem32[t1 + r_idx * 4] = r_x:32
                    r_x += t0
                    addr_stack @t1, frame.hs1p
                    mem32[t1 + r_idx * 4] = r_x:32

                    r_idx += 1
                end
                mem64[stack + frame.hs_cnt] = r_idx
            end

            // Optical horizontal stem darkening (macOS weight at small ppem)
            r_x = 0
            a0 = mem64[stack + frame.req]
            t0:32 = mem32[a0 + RastRequest.flags]
            t0 &= FLAG_NO_DARKEN
            if t0 == 0 then
                t1:32 = mem32[a0 + RastRequest.ppem_q6]
                if t1 <=u 12 * 64 then
                    r_x = 6
                elseif t1 <=u 18 * 64 then
                    r_x = 4
                elseif t1 <=u 26 * 64 then
                    r_x = 2
                end
                if r_x ~= 0 then
                    a0 := r_p0
                    a1 = 2          // weight
                    invoke math.read_le16_u
                    if res >=u 600 then
                        t0 := r_x
                        t0 <<= 1
                        t0 += r_x
                        t0 >>>= 2
                        r_x := t0
                    end
                end
            end
            mem64[stack + frame.dark_q6] = r_x

            // Set up scratch pointers inside cache buffer
            t0 = mem64[stack + frame.svc]
            t0 = mem64[t0 + Service.cache_ptr]
            movi @t1, OFF_SCRATCH
            t0 += t1
            mem64[stack + frame.pts_x] = t0
            t0 += 2048
            mem64[stack + frame.pts_y] = t0
            t0 += 2048
            mem64[stack + frame.sub_row] = t0

            a0 = mem64[stack + frame.req]
            t0:32 = mem32[a0 + RastRequest.phase]
            t0 <<= 4                // phase * 16
            mem64[stack + frame.phase_q6] = t0

            movi @t0, 0x7FFFFFFF
            mem64[stack + frame.min_x] = t0
            mem64[stack + frame.min_y] = t0
            movi @t0, -0x7FFFFFFF
            mem64[stack + frame.max_x] = t0
            mem64[stack + frame.max_y] = t0

            // Transform all npts vertices into device 26.6 space (with stem darkening + blue zones + h-stems)
            r_idx = 0
            while t0 == t0 do
                t0 = mem64[stack + frame.npts]
                if r_idx >=u t0 then
                    break
                end
                // vo = verts_off + r_idx * 8
                r_acc = mem64[stack + frame.verts_off]
                t0 := r_idx
                t0 <<= 3
                r_acc += t0

                // x_fu, y_fu, nx_q14
                a0 := r_p0
                a1 := r_acc
                invoke math.read_le16_s
                r_x := res

                a0 := r_p0
                a1 := r_acc
                a1 += 2
                invoke math.read_le16_s
                r_y := res

                // xq = ((x_fu * s16 + 32768) >>> 16) + ((nx_q14 * dark_q6) >>> 14) + phase_q6
                r_x *= r_p1
                movi @t0, 32768
                r_x += t0
                r_x >>>= 16
                t0 = mem64[stack + frame.dark_q6]
                if t0 ~= 0 then
                    a0 := r_p0
                    a1 := r_acc
                    a1 += 4
                    invoke math.read_le16_s
                    t0 = mem64[stack + frame.dark_q6]
                    res *= t0
                    res >>>= 14
                    r_x += res
                end
                t0 = mem64[stack + frame.phase_q6]
                r_x += t0
                t0 = mem64[stack + frame.mode]
                if t0 == MODE_LCD_RGB then
                    t1 := r_x
                    r_x <<= 1
                    r_x += t1
                end

                // yq = (y_fu * s16 + 32768) >>> 16, then h-stem snap or blue-zone warp
                a2 := r_y           // keep raw y_fu in a2
                r_y *= r_p1
                movi @t0, 32768
                r_y += t0
                r_y >>>= 16

                t0 = mem64[stack + frame.do_hint]
                if t0 ~= 0 then
                    a3 = 0          // snapped = 0
                    a4 = 0          // hsi = 0
                    a5 = mem64[stack + frame.hs_cnt]
                    while a4 <u a5 do
                        addr_stack @t0, frame.hs0_fu
                        t1:32 = mem32[t0 + a4 * 4]
                        t1 <<= 32
                        t1 >>>= 32
                        t0 := a2
                        t0 -= t1
                        if t0 <s 0 then
                            t0 = -t0
                        end
                        if t0 <=s 10 then
                            addr_stack @t0, frame.hs0p
                            r_y:32 = mem32[t0 + a4 * 4]
                            r_y <<= 32
                            r_y >>>= 32
                            a3 = 1
                            break
                        end
                        addr_stack @t0, frame.hs1_fu
                        t1:32 = mem32[t0 + a4 * 4]
                        t1 <<= 32
                        t1 >>>= 32
                        t0 := a2
                        t0 -= t1
                        if t0 <s 0 then
                            t0 = -t0
                        end
                        if t0 <=s 10 then
                            addr_stack @t0, frame.hs1p
                            r_y:32 = mem32[t0 + a4 * 4]
                            r_y <<= 32
                            r_y >>>= 32
                            a3 = 1
                            break
                        end
                        a4 += 1
                    end
                    if a3 == 0 then
                        a0 := r_y
                        addr_stack @a1, frame.zones
                        invoke _warp_y_q6
                        r_y := res
                    end
                end

                t0 = mem64[stack + frame.pts_x]
                mem32[t0 + r_idx * 4] = r_x:32
                t0 = mem64[stack + frame.pts_y]
                mem32[t0 + r_idx * 4] = r_y:32

                t0 = mem64[stack + frame.min_x]
                if r_x <s t0 then
                    mem64[stack + frame.min_x] = r_x
                end
                t0 = mem64[stack + frame.max_x]
                if r_x >s t0 then
                    mem64[stack + frame.max_x] = r_x
                end
                t0 = mem64[stack + frame.min_y]
                if r_y <s t0 then
                    mem64[stack + frame.min_y] = r_y
                end
                t0 = mem64[stack + frame.max_y]
                if r_y >s t0 then
                    mem64[stack + frame.max_y] = r_y
                end
                r_idx += 1
            end

            // Compute tight pixel bounding box (+1 px pad; LCD aligns to 3 subpixels + FIR halo)
            t0 = mem64[stack + frame.mode]
            if t0 == MODE_LCD_RGB then
                a0 = mem64[stack + frame.min_x]
                a0 >>>= 6
                a0 -= 3
                if a0 <s 0 then
                    a0 -= 2
                end
                a1 = 3
                invoke math.divide_signed_32
                r_x := res
                mem64[stack + frame.px0] = r_x

                a0 = mem64[stack + frame.max_x]
                a0 += 63
                a0 >>>= 6
                a0 += 4
                if a0 >=s 0 then
                    a0 += 2
                end
                a1 = 3
                invoke math.divide_signed_32
                res -= r_x
                mem64[stack + frame.out_w] = res
                t0 := res
                t0 <<= 1
                t0 += res
                mem64[stack + frame.cols] = t0
            else
                r_x = mem64[stack + frame.min_x]
                r_x >>>= 6
                r_x -= 1
                mem64[stack + frame.px0] = r_x

                t0 = mem64[stack + frame.max_x]
                t0 += 63
                t0 >>>= 6
                t0 += 1
                t0 -= r_x
                mem64[stack + frame.out_w] = t0
                mem64[stack + frame.cols] = t0
            end

            r_y = mem64[stack + frame.min_y]
            r_y >>>= 6
            r_y -= 1
            t0 = mem64[stack + frame.max_y]
            t0 += 63
            t0 >>>= 6
            t0 += 1
            mem64[stack + frame.py_top] = t0
            t0 -= r_y
            mem64[stack + frame.out_h] = t0

            // Validate dimensions
            t1 = mem64[stack + frame.out_w]
            if t1 <=s 0 then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            if t0 <=s 0 then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            t1 = mem64[stack + frame.cols]
            if t1 >s MAX_RAST_COLS then
                res = 0
                goto .done
            end
            if t0 >s MAX_RAST_ROWS then
                res = 0
                goto .done
            end

            // Bias all points to local top-left origin (Y-down!)
            r_x = mem64[stack + frame.px0]
            t0 = mem64[stack + frame.mode]
            if t0 == MODE_LCD_RGB then
                t1 := r_x
                r_x <<= 1
                r_x += t1
            end
            r_x <<= 6
            r_y = mem64[stack + frame.py_top]
            r_y <<= 6

            r_idx = 0
            r_acc = mem64[stack + frame.npts]
            a2 = mem64[stack + frame.pts_x]
            a3 = mem64[stack + frame.pts_y]
            while r_idx <u r_acc do
                t0:32 = mem32[a2 + r_idx * 4]
                t0 <<= 32
                t0 >>>= 32
                t0 -= r_x
                mem32[a2 + r_idx * 4] = t0:32

                t0:32 = mem32[a3 + r_idx * 4]
                t0 <<= 32
                t0 >>>= 32
                t1 := r_y
                t1 -= t0
                mem32[a3 + r_idx * 4] = t1:32
                r_idx += 1
            end

            // Allocate mask + transient area/cover workspace from arena
            r_x = mem64[stack + frame.cols]
            r_x += 1
            t0 = mem64[stack + frame.out_h]
            r_x *= t0               // cell_cnt
            r_y := r_x
            r_y <<= 3               // cell_bytes = cell_cnt * 8

            t1 = mem64[stack + frame.out_w]
            a0 = mem64[stack + frame.mode]
            if a0 == MODE_LCD_RGB then
                a1 := t1
                t1 <<= 1
                t1 += a1
            end
            mem64[stack + frame.stride_b] = t1
            t1 *= t0                // mask_bytes
            t1 += 3
            t1 >>= 2
            t1 <<= 2                // mask_aligned
            mem64[stack + frame.mask_aligned] = t1

            a2 := t1
            a2 += r_y               // total transient need
            a3 = mem64[stack + frame.svc]
            a4:32 = mem32[a3 + Service.arena_cap]
            if a2 >u a4 then
                res = 0
                goto .done
            end
            a5:32 = mem32[a3 + Service.arena_pos]
            a5 += a2
            if a5 >u a4 then
                a0 := a3
                invoke _clear_cache_slots
                t0:32 = mem32[a3 + Service.resets]
                t0 += 1
                mem32[a3 + Service.resets] = t0:32
            end

            a5:32 = mem32[a3 + Service.arena_pos]
            mem64[stack + frame.mask_off] = a5

            // dst_mask = cache_ptr + OFF_ARENA + mask_off
            t0 = mem64[a3 + Service.cache_ptr]
            movi @t1, OFF_ARENA
            t0 += t1
            t0 += a5
            mem64[stack + frame.dst_mask] = t0

            // area_buf = dst_mask + mask_aligned, cover_buf = area_buf + cell_cnt * 4
            t1 = mem64[stack + frame.mask_aligned]
            t0 += t1
            mem64[stack + frame.area_buf] = t0
            a0 := r_x
            a0 <<= 2
            a0 += t0
            mem64[stack + frame.cover_buf] = a0

            // Zero area_buf & cover_buf (r_x cells each)
            r_idx = 0
            t1 = 0
            while r_idx <u r_x do
                mem32[t0 + r_idx * 4] = t1:32
                mem32[a0 + r_idx * 4] = t1:32
                r_idx += 1
            end

            // Populate stack-local AreaGrid
            addr_stack @a1, frame.grid
            mem64[a1 + AreaGrid.area] = t0
            mem64[a1 + AreaGrid.cover] = a0
            t0 = mem64[stack + frame.cols]
            mem32[a1 + AreaGrid.cols] = t0:32
            t0 = mem64[stack + frame.out_h]
            mem32[a1 + AreaGrid.rows] = t0:32

            // Walk all contours and emit exact analytic lines & quadratic Beziers
            t0 = 0
            mem64[stack + frame.c_start] = t0
            mem64[stack + frame.ci] = t0

            while t0 == t0 do
                t0 = mem64[stack + frame.ci]
                t1 = mem64[stack + frame.ncont]
                if t0 >=u t1 then
                    break
                end
                a0 := r_p0
                a1 = mem64[stack + frame.end_pts_off]
                t0 <<= 1
                a1 += t0
                invoke math.read_le16_u
                t1 = mem64[stack + frame.npts]
                if res >=u t1 then
                    res = 0
                    goto .done
                end
                mem64[stack + frame.c_end] = res

                r_x = mem64[stack + frame.c_start]
                if r_x <=u res then
                    // Determine contour start on-curve point (st_x, st_y) & iteration range [r_idx..lim]
                    a2 = mem64[stack + frame.flg_off]
                    a3 := r_p0
                    a3 += a2
                    a4 = mem64[stack + frame.pts_x]
                    a5 = mem64[stack + frame.pts_y]

                    t0 = mem8[a3 + r_x]
                    t0 &= 1
                    if t0 ~= 0 then
                        t0:32 = mem32[a4 + r_x * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        mem64[stack + frame.st_x] = t0
                        t0:32 = mem32[a5 + r_x * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        mem64[stack + frame.st_y] = t0
                        r_idx := r_x
                        r_idx += 1
                        mem64[stack + frame.lim] = res
                    else
                        t0 = mem8[a3 + res]
                        t0 &= 1
                        if t0 ~= 0 then
                            t0:32 = mem32[a4 + res * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            mem64[stack + frame.st_x] = t0
                            t0:32 = mem32[a5 + res * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            mem64[stack + frame.st_y] = t0
                            if res >u r_x then
                                r_idx := r_x
                                t1 := res
                                t1 -= 1
                                mem64[stack + frame.lim] = t1
                            else
                                r_idx := res
                                r_idx += 1
                                mem64[stack + frame.lim] = res
                            end
                        else
                            t0:32 = mem32[a4 + res * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            t1:32 = mem32[a4 + r_x * 4]
                            t1 <<= 32
                            t1 >>>= 32
                            t0 += t1
                            t0 >>>= 1
                            mem64[stack + frame.st_x] = t0

                            t0:32 = mem32[a5 + res * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            t1:32 = mem32[a5 + r_x * 4]
                            t1 <<= 32
                            t1 >>>= 32
                            t0 += t1
                            t0 >>>= 1
                            mem64[stack + frame.st_y] = t0
                            r_idx := r_x
                            mem64[stack + frame.lim] = res
                        end
                    end

                    // cx_p in r_x, cy_p in r_y
                    r_x = mem64[stack + frame.st_x]
                    r_y = mem64[stack + frame.st_y]
                    t0 = 0
                    mem64[stack + frame.has_off] = t0
                    mem64[stack + frame.ox_p] = t0
                    mem64[stack + frame.oy_p] = t0

                    t0 = mem64[stack + frame.lim]
                    while r_idx <=u t0 do
                        t0 = mem64[stack + frame.pts_x]
                        r_acc:32 = mem32[t0 + r_idx * 4]
                        r_acc <<= 32
                        r_acc >>>= 32   // qx
                        t0 = mem64[stack + frame.pts_y]
                        r_p1:32 = mem32[t0 + r_idx * 4]
                        r_p1 <<= 32
                        r_p1 >>>= 32    // qy

                        t0 = mem64[stack + frame.flg_off]
                        t0 += r_p0
                        t1 = mem8[t0 + r_idx]
                        t1 &= 1
                        if t1 == 0 then
                            // Off-curve control point
                            t0 = mem64[stack + frame.has_off]
                            if t0 ~= 0 then
                                // Implied on-curve midpoint (mx, my)
                                a3 = mem64[stack + frame.ox_p]
                                a4 = mem64[stack + frame.oy_p]
                                t0 := a3
                                t0 += r_acc
                                t0 >>>= 1
                                t1 := a4
                                t1 += r_p1
                                t1 >>>= 1

                                // Pack (mx, my) into a5
                                a5 := t1
                                a5 <<= 32
                                a2:32 := t0:32
                                a5 |= a2

                                addr_stack @a0, frame.grid
                                a1 := r_x
                                a2 := r_y
                                r_x := t0
                                r_y := t1
                                invoke _area_emit_quad
                            end
                            mem64[stack + frame.ox_p] = r_acc
                            mem64[stack + frame.oy_p] = r_p1
                            t0 = 1
                            mem64[stack + frame.has_off] = t0
                        else
                            // On-curve point
                            t0 = mem64[stack + frame.has_off]
                            if t0 ~= 0 then
                                a5 := r_p1
                                a5 <<= 32
                                a2:32 := r_acc:32
                                a5 |= a2
                                addr_stack @a0, frame.grid
                                a1 := r_x
                                a2 := r_y
                                a3 = mem64[stack + frame.ox_p]
                                a4 = mem64[stack + frame.oy_p]
                                invoke _area_emit_quad
                                t0 = 0
                                mem64[stack + frame.has_off] = t0
                            else
                                addr_stack @a0, frame.grid
                                a1 := r_x
                                a2 := r_y
                                a3 := r_acc
                                a4 := r_p1
                                invoke _area_emit_line
                            end
                            r_x := r_acc
                            r_y := r_p1
                        end
                        r_idx += 1
                        t0 = mem64[stack + frame.lim]
                    end

                    // Close contour back to (st_x, st_y)
                    t0 = mem64[stack + frame.has_off]
                    if t0 ~= 0 then
                        a5 = mem64[stack + frame.st_y]
                        a5 <<= 32
                        a2 = mem64[stack + frame.st_x]
                        a2:32 := a2:32
                        a5 |= a2
                        addr_stack @a0, frame.grid
                        a1 := r_x
                        a2 := r_y
                        a3 = mem64[stack + frame.ox_p]
                        a4 = mem64[stack + frame.oy_p]
                        invoke _area_emit_quad
                    else
                        addr_stack @a0, frame.grid
                        a1 := r_x
                        a2 := r_y
                        a3 = mem64[stack + frame.st_x]
                        a4 = mem64[stack + frame.st_y]
                        invoke _area_emit_line
                    end
                end

                t0 = mem64[stack + frame.c_end]
                t0 += 1
                mem64[stack + frame.c_start] = t0
                t1 = mem64[stack + frame.ci]
                t1 += 1
                mem64[stack + frame.ci] = t1
            end

            // Prefix-sum signed area + cover into final 8-bit coverage mask
            // (plus balanced 5-tap FIR [8, 77, 86, 77, 8] / 256 for LCD RGB!)
            r_idx = 0               // row r = 0..out_h-1
            r_p0 = mem64[stack + frame.area_buf]
            r_p1 = mem64[stack + frame.cover_buf]

            while t0 == t0 do
                t0 = mem64[stack + frame.out_h]
                if r_idx >=u t0 then
                    break
                end
                // roff = r * (cols + 1)
                a0 = mem64[stack + frame.cols]
                a1 := a0
                a1 += 1
                a1 *= r_idx         // roff
                r_acc = 0

                a2 = mem64[stack + frame.mode]
                if a2 == MODE_LCD_RGB then
                    // Prefix sum into sub_row[0..cols-1]
                    a3 = mem64[stack + frame.sub_row]
                    r_x = 0
                    while r_x <u a0 do
                        a4 := a1
                        a4 += r_x
                        t0:32 = mem32[r_p0 + a4 * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        t1 := r_acc
                        t1 <<= 7
                        t0 += t1
                        t1:32 = mem32[r_p1 + a4 * 4]
                        t1 <<= 32
                        t1 >>>= 32
                        r_acc += t1
                        if t0 <s 0 then
                            t0 = -t0
                        end
                        t1 = 255
                        t0 *= t1
                        movi @t1, 4096
                        t0 += t1
                        t0 >>= 13
                        if t0 >u 255 then
                            t0 = 255
                        end
                        mem8[a3 + r_x] = t0:32
                        r_x += 1
                    end

                    // 5-tap ClearType FIR filter: [8, 77, 86, 77, 8] / 256
                    a4 = mem64[stack + frame.stride_b]
                    a4 *= r_idx
                    t0 = mem64[stack + frame.dst_mask]
                    a4 += t0
                    r_x = 0
                    while r_x <u a0 do
                        // outer sum = (v_m2 + v_p2) * 8
                        r_y = 0
                        if r_x >=u 2 then
                            t0 := r_x
                            t0 -= 2
                            r_y = mem8[a3 + t0]
                        end
                        t0 := r_x
                        t0 += 2
                        if t0 <u a0 then
                            t1 = mem8[a3 + t0]
                            r_y += t1
                        end
                        r_y <<= 3

                        // mid sum = (v_m1 + v_p1) * 77
                        a5 = 0
                        if r_x >=u 1 then
                            t0 := r_x
                            t0 -= 1
                            a5 = mem8[a3 + t0]
                        end
                        t0 := r_x
                        t0 += 1
                        if t0 <u a0 then
                            t1 = mem8[a3 + t0]
                            a5 += t1
                        end
                        t0 = 77
                        a5 *= t0
                        r_y += a5

                        // center = v_0 * 86
                        t0 = mem8[a3 + r_x]
                        t1 = 86
                        t0 *= t1
                        r_y += t0
                        r_y += 128
                        r_y >>= 8
                        if r_y >u 255 then
                            r_y = 255
                        end
                        mem8[a4 + r_x] = r_y:32
                        r_x += 1
                    end
                else
                    // Grayscale AA direct output
                    a4 = mem64[stack + frame.stride_b]
                    a4 *= r_idx
                    t0 = mem64[stack + frame.dst_mask]
                    a4 += t0
                    r_x = 0
                    while r_x <u a0 do
                        a5 := a1
                        a5 += r_x
                        t0:32 = mem32[r_p0 + a5 * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        t1 := r_acc
                        t1 <<= 7
                        t0 += t1
                        t1:32 = mem32[r_p1 + a5 * 4]
                        t1 <<= 32
                        t1 >>>= 32
                        r_acc += t1
                        if t0 <s 0 then
                            t0 = -t0
                        end
                        t1 = 255
                        t0 *= t1
                        movi @t1, 4096
                        t0 += t1
                        t0 >>= 13
                        if t0 >u 255 then
                            t0 = 255
                        end
                        mem8[a4 + r_x] = t0:32
                        r_x += 1
                    end
                end
                r_idx += 1
            end

            // Commit arena_pos & CacheSlot metadata
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.mask_off]
            t1 = mem64[stack + frame.mask_aligned]
            t1 += t0
            mem32[a0 + Service.arena_pos] = t1:32
            t1:32 = mem32[a0 + Service.outline_rasts]
            t1 += 1
            mem32[a0 + Service.outline_rasts] = t1:32

            a1 = mem64[stack + frame.slot]
            mem32[a1 + CacheSlot.mask_off] = t0:32
            t0 = mem64[stack + frame.out_w]
            mem16[a1 + CacheSlot.w] = t0:32
            t0 = mem64[stack + frame.out_h]
            mem16[a1 + CacheSlot.h] = t0:32
            t0 = mem64[stack + frame.px0]
            mem16[a1 + CacheSlot.bear_x] = t0:32
            t0 = mem64[stack + frame.py_top]
            mem16[a1 + CacheSlot.bear_y] = t0:32
            t0 = mem64[stack + frame.stride_b]
            mem16[a1 + CacheSlot.stride] = t0:32
            t0 = mem64[stack + frame.mode]
            mem8[a1 + CacheSlot.mode] = t0:32
            t0 = 1
            mem8[a1 + CacheSlot.valid] = t0:32
            res = 1
        .done:
        end
        ret
    end

// _ensure_msdf_chunk(arg0=service, arg1=face, arg2=fb, arg3=face_len, arg4=cid) -> ret0=buf_ptr (0 on error)
_ensure_msdf_chunk:
    do
        let svc_in @ abi.arg0, face_in @ abi.arg1, fb_in @ abi.arg2, flen_in @ abi.arg3, cid_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0, ok_z @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, face: u64, fb: u64, face_len: u64, cid: u64, msdf_sec: u64, msdf_len: u64, buf_ptr: u64), align 16
            let coff @ abi.s0, clen @ abi.s1, rlen @ abi.s2, dir_off @ abi.s3

            mem64[stack + frame.svc] = svc_in
            face_in:32 := face_in:32
            cid_in:32 := cid_in:32
            mem64[stack + frame.face] = face_in
            mem64[stack + frame.fb] = fb_in
            mem64[stack + frame.face_len] = flen_in
            mem64[stack + frame.cid] = cid_in

            t0 = mem64[svc_in + Service.cache_ptr]
            movi @t1, OFF_MSDF_CHUNK
            t0 += t1
            mem64[stack + frame.buf_ptr] = t0

            // Cache hit on currently inflated MTSDF chunk?
            t1:32 = mem32[svc_in + Service.msdf_cur_face]
            if t1 == face_in then
                t1:32 = mem32[svc_in + Service.msdf_cur_cid]
                if t1 == cid_in then
                    res := t0
                    goto .done
                end
            end

            // Read msdf_off (+48) and msdf_len (+52)
            a0 := fb_in
            a1 = 48
            invoke math.read_le32_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.msdf_sec] = res

            a0 = mem64[stack + frame.fb]
            a1 = 52
            invoke math.read_le32_u
            if res <u 4 then
                res = 0
                goto .done
            end
            mem64[stack + frame.msdf_len] = res

            t0 = mem64[stack + frame.msdf_sec]
            t0 += res
            t1 = mem64[stack + frame.face_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end

            // Read nchunks at msdf_sec
            a0 = mem64[stack + frame.fb]
            a1 = mem64[stack + frame.msdf_sec]
            invoke math.read_le32_u
            t0 = mem64[stack + frame.cid]
            if t0 >=u res then
                res = 0
                goto .done
            end

            // Validate directory entry fits in msdf_len: 4 + (cid+1)*12 <= msdf_len
            t1 := t0
            t1 += 1
            a0 := t1
            a0 <<= 3
            t1 <<= 2
            a0 += t1
            a0 += 4
            t1 = mem64[stack + frame.msdf_len]
            if a0 >u t1 then
                res = 0
                goto .done
            end

            // dir_off = msdf_sec + 4 + cid * 12
            dir_off := t0
            dir_off <<= 3
            t0 <<= 2
            dir_off += t0
            dir_off += 4
            t0 = mem64[stack + frame.msdf_sec]
            dir_off += t0

            a0 = mem64[stack + frame.fb]
            a1 := dir_off
            invoke math.read_le32_u
            coff := res

            a0 = mem64[stack + frame.fb]
            a1 := dir_off
            a1 += 4
            invoke math.read_le32_u
            clen := res

            a0 = mem64[stack + frame.fb]
            a1 := dir_off
            a1 += 8
            invoke math.read_le32_u
            rlen := res

            movi @t0, MSDF_CHUNK_CAP
            if rlen >u t0 then
                res = 0
                goto .done
            end
            t0 := coff
            t0 += clen
            t1 = mem64[stack + frame.msdf_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end

            // Inflate zlib chunk via std/compress/deflate.asm
            a0 = mem64[stack + frame.fb]
            t0 = mem64[stack + frame.msdf_sec]
            a0 += t0
            a0 += coff
            a1 := clen
            a2 = mem64[stack + frame.buf_ptr]
            movi @a3, MSDF_CHUNK_CAP
            a4 = mem64[stack + frame.svc]
            a4 = mem64[a4 + Service.cache_ptr]
            movi @t0, OFF_DEFLATE_WS
            a4 += t0
            invoke deflate.zlib_decompress
            if ok_z == 0 then
                res = 0
                goto .done
            end

            a1 := res
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.face]
            mem32[a0 + Service.msdf_cur_face] = t0:32
            t0 = mem64[stack + frame.cid]
            mem32[a0 + Service.msdf_cur_cid] = t0:32
            mem32[a0 + Service.msdf_cur_len] = a1:32
            res = mem64[stack + frame.buf_ptr]
        .done:
        end
        ret
    end

// _med3_u32(arg0=a, arg1=b, arg2=c) -> ret0=median(a, b, c)
_med3_u32:
    do
        let a @ abi.arg0, b @ abi.arg1, c @ abi.arg2
        let res @ abi.ret0
        let mn @ abi.t0, mx @ abi.t1

        a:32 := a:32
        b:32 := b:32
        c:32 := c:32
        if b <u a then
            mn := b
            mx := a
        else
            mn := a
            mx := b
        end
        if c <u mx then
            mx := c
        end
        if mn >u mx then
            res := mn
        else
            res := mx
        end
        ret
    end

// _raster_msdf_to_slot(arg0=service, arg1=req, arg2=slot) -> ret0=ok (1=ok, 0=fallback to outline)
_raster_msdf_to_slot:
    do
        let svc_in @ abi.arg0, req_in @ abi.arg1, slot_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, req: u64, slot: u64, fb: u64, met_off: u64, tile: u64, tw: u64, th: u64, upem: u64, dens: u64, pxr: u64, tx0_fu: u64, ty0_fu: u64, ppem_q6: u64, phase_q6: u64, px0: u64, py_top: u64, out_w: u64, out_h: u64, mask_off: u64, dst_mask: u64, step_q8: u64, sd_scale_q8: u64, u0_q8: u64, v_q8: u64, row: u64, col: u64, max_u: u64, max_v: u64, fv: u64, ifv: u64, r0_off: u64, r1_off: u64, drow: u64, u_q8: u64, tr: u64, tg: u64, tb: u64, ta: u64), align 16
            let r_s0 @ abi.s0, r_s1 @ abi.s1, r_s2 @ abi.s2, r_s3 @ abi.s3, r_s4 @ abi.s4, r_s5 @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.req] = req_in
            mem64[stack + frame.slot] = slot_in

            r_s0 = mem64[req_in + RastRequest.fb]
            mem64[stack + frame.fb] = r_s0

            // met_off = metrics_off + pgid * 32
            a0 := r_s0
            a1 = 36
            invoke math.read_le32_u
            r_s1 := res
            t1 = mem64[stack + frame.req]
            t0:32 = mem32[t1 + RastRequest.pgid]
            t0 <<= 5
            r_s1 += t0
            mem64[stack + frame.met_off] = r_s1

            // mch = le16u(fb, met_off + 16)
            a0 := r_s0
            a1 := r_s1
            a1 += 16
            invoke math.read_le16_u
            movi @t0, 0xFFFF
            if res == t0 then
                res = 0
                goto .done
            end
            r_s2 := res             // mch

            // tw = fb[met_off + 18], th = fb[met_off + 19]
            t0 := r_s0
            t0 += r_s1
            r_s3 = mem8[t0 + 18]
            r_s4 = mem8[t0 + 19]
            if r_s3 <u 2 then
                res = 0
                goto .done
            end
            if r_s4 <u 2 then
                res = 0
                goto .done
            end
            mem64[stack + frame.tw] = r_s3
            mem64[stack + frame.th] = r_s4

            // moff = le32u(fb, met_off + 20)
            a0 := r_s0
            a1 := r_s1
            a1 += 20
            invoke math.read_le32_u
            r_s5 := res

            // Inflate / fetch MTSDF chunk
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.req]
            a1:32 = mem32[t0 + RastRequest.face]
            a2 := r_s0
            a3:32 = mem32[t0 + RastRequest.face_len]
            a4 := r_s2
            invoke _ensure_msdf_chunk
            if res == 0 then
                res = 0
                goto .done
            end

            // Bounds-check tile slice against msdf_cur_len: moff + tw * th * 4 <= msdf_cur_len
            a1 := res
            t0 := r_s3
            t0 *= r_s4
            t0 <<= 2
            t0 += r_s5
            a0 = mem64[stack + frame.svc]
            t1:32 = mem32[a0 + Service.msdf_cur_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end
            a1 += r_s5
            mem64[stack + frame.tile] = a1

            // Read face upem (+6), dens (+22), pxr (+24)
            a0 := r_s0
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.upem] = res

            a0 := r_s0
            a1 = 22
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.dens] = res

            a0 := r_s0
            a1 = 24
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.pxr] = res

            // Read tx0_fu (+24), ty0_fu (+26), xmin (+4), ymin (+6), xmax (+8), ymax (+10)
            a0 := r_s0
            a1 := r_s1
            a1 += 24
            invoke math.read_le16_s
            mem64[stack + frame.tx0_fu] = res

            a0 := r_s0
            a1 := r_s1
            a1 += 26
            invoke math.read_le16_s
            mem64[stack + frame.ty0_fu] = res

            // s16 = (ppem_q6 << 16) / upem
            a0 = mem64[stack + frame.req]
            t0:32 = mem32[a0 + RastRequest.ppem_q6]
            if t0 == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.ppem_q6] = t0
            t1:32 = mem32[a0 + RastRequest.phase]
            t1 <<= 4
            mem64[stack + frame.phase_q6] = t1

            a0 := t0
            a0 <<= 16
            a1 = mem64[stack + frame.upem]
            invoke math.divide_unsigned_64
            r_s2 := res             // s16

            // px0 = (((xmin_fu * s16) >>> 16) + phase_q6) >>> 6 - 1
            a0 := r_s0
            a1 := r_s1
            a1 += 4
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 16
            t0 = mem64[stack + frame.phase_q6]
            res += t0
            res >>>= 6
            res -= 1
            mem64[stack + frame.px0] = res
            r_s3 := res             // px0

            // px1 = (((xmax_fu * s16) >>> 16) + phase_q6 + 63) >>> 6 + 1
            a0 := r_s0
            a1 := r_s1
            a1 += 8
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 16
            t0 = mem64[stack + frame.phase_q6]
            res += t0
            res += 63
            res >>>= 6
            res += 1
            res -= r_s3
            mem64[stack + frame.out_w] = res

            // py_bot = ((ymin_fu * s16) >>> 16) >>> 6 - 1
            a0 := r_s0
            a1 := r_s1
            a1 += 6
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 22
            res -= 1
            r_s4 := res             // py_bot

            // py_top = (((ymax_fu * s16) >>> 16) + 63) >>> 6 + 1
            a0 := r_s0
            a1 := r_s1
            a1 += 10
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 16
            res += 63
            res >>>= 6
            res += 1
            mem64[stack + frame.py_top] = res
            res -= r_s4
            mem64[stack + frame.out_h] = res

            // Check out_w, out_h in [1..MAX_MSDF_DIM]
            t0 = mem64[stack + frame.out_w]
            if t0 <=s 0 then
                res = 0
                goto .done
            end
            if res <=s 0 then
                res = 0
                goto .done
            end
            if t0 >s MAX_MSDF_DIM then
                res = 0
                goto .done
            end
            if res >s MAX_MSDF_DIM then
                res = 0
                goto .done
            end

            // Allocate mask from arena
            a1 := t0
            a1 *= res
            a0 = mem64[stack + frame.svc]
            t1:32 = mem32[a0 + Service.arena_cap]
            if a1 >u t1 then
                res = 0
                goto .done
            end
            invoke _arena_alloc
            movi @t0, 0xFFFFFFFF
            if res == t0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.mask_off] = res
            a0 = mem64[stack + frame.svc]
            t0 = mem64[a0 + Service.cache_ptr]
            movi @t1, OFF_ARENA
            t0 += t1
            t1 = mem64[stack + frame.mask_off]
            t0 += t1
            mem64[stack + frame.dst_mask] = t0

            // step_q8 = ((dens << 14) + (ppem_q6 >> 1)) / ppem_q6
            a0 = mem64[stack + frame.dens]
            a0 <<= 14
            a1 = mem64[stack + frame.ppem_q6]
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            mem64[stack + frame.step_q8] = res

            // sd_scale_q8 = ((pxr * ppem_q6 * 4) + (dens >> 1)) / dens
            a0 = mem64[stack + frame.pxr]
            t0 = mem64[stack + frame.ppem_q6]
            a0 *= t0
            a0 <<= 2
            a1 = mem64[stack + frame.dens]
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            mem64[stack + frame.sd_scale_q8] = res

            // u0_q8 = sdiv64((px0*64 + 32 - phase_q6) * dens * 256, ppem_q6) - sdiv64(tx0_fu * dens * 256, upem)
            a0 = mem64[stack + frame.px0]
            a0 <<= 6
            a0 += 32
            t0 = mem64[stack + frame.phase_q6]
            a0 -= t0
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.ppem_q6]
            invoke math.divide_signed_64
            r_s3 := res

            a0 = mem64[stack + frame.tx0_fu]
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.upem]
            invoke math.divide_signed_64
            r_s3 -= res
            mem64[stack + frame.u0_q8] = r_s3

            // v0_q8 = sdiv64(ty0_fu * dens * 256, upem) - sdiv64((py_top*64 - 32) * dens * 256, ppem_q6)
            a0 = mem64[stack + frame.ty0_fu]
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.upem]
            invoke math.divide_signed_64
            r_s3 := res

            a0 = mem64[stack + frame.py_top]
            a0 <<= 6
            a0 -= 32
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.ppem_q6]
            invoke math.divide_signed_64
            r_s3 -= res
            mem64[stack + frame.v_q8] = r_s3

            t0 = mem64[stack + frame.tw]
            t0 -= 1
            mem64[stack + frame.max_u] = t0
            t0 = mem64[stack + frame.th]
            t0 -= 1
            mem64[stack + frame.max_v] = t0

            // Evaluate every pixel (row, col) via integer bilinear interpolation + median3(R,G,B) + A gate
            t0 = 0
            mem64[stack + frame.row] = t0

            while t0 == t0 do
                t0 = mem64[stack + frame.row]
                t1 = mem64[stack + frame.out_h]
                if t0 >=s t1 then
                    break
                end

                // iv0, fv, iv1, ifv
                a0 = mem64[stack + frame.v_q8]
                a1 := a0
                a1 >>>= 8           // iv0
                a2 := a0
                a2 &= 255           // fv
                t1 = mem64[stack + frame.max_v]
                if a1 <s 0 then
                    a1 = 0
                    a2 = 0
                elseif a1 >=s t1 then
                    a1 := t1
                    a2 = 0
                end
                a3 := a1
                a3 += 1
                if a3 >s t1 then
                    a3 := t1
                end
                mem64[stack + frame.fv] = a2
                a4 = 256
                a4 -= a2
                mem64[stack + frame.ifv] = a4

                // r0_off = (iv0 * tw) << 2, r1_off = (iv1 * tw) << 2
                t1 = mem64[stack + frame.tw]
                a1 *= t1
                a1 <<= 2
                mem64[stack + frame.r0_off] = a1
                a3 *= t1
                a3 <<= 2
                mem64[stack + frame.r1_off] = a3

                // drow = row * out_w
                t1 = mem64[stack + frame.out_w]
                t0 *= t1
                mem64[stack + frame.drow] = t0

                t0 = mem64[stack + frame.u0_q8]
                mem64[stack + frame.u_q8] = t0
                t0 = 0
                mem64[stack + frame.col] = t0

                while t0 == t0 do
                    t0 = mem64[stack + frame.col]
                    t1 = mem64[stack + frame.out_w]
                    if t0 >=s t1 then
                        break
                    end

                    // iu0, fu, iu1, ifu
                    a0 = mem64[stack + frame.u_q8]
                    a1 := a0
                    a1 >>>= 8       // iu0
                    a2 := a0
                    a2 &= 255       // fu
                    t1 = mem64[stack + frame.max_u]
                    if a1 <s 0 then
                        a1 = 0
                        a2 = 0
                    elseif a1 >=s t1 then
                        a1 := t1
                        a2 = 0
                    end
                    a3 := a1
                    a3 += 1
                    if a3 >s t1 then
                        a3 := t1
                    end
                    a4 = 256
                    a4 -= a2        // ifu

                    // Compute 4 RGBA pointers in r_s0..r_s3
                    r_s4 = mem64[stack + frame.tile]
                    t0 = mem64[stack + frame.r0_off]
                    t1 = mem64[stack + frame.r1_off]
                    a1 <<= 2
                    a3 <<= 2
                    r_s0 := r_s4
                    r_s0 += t0
                    r_s0 += a1      // p00
                    r_s1 := r_s4
                    r_s1 += t0
                    r_s1 += a3      // p10
                    r_s2 := r_s4
                    r_s2 += t1
                    r_s2 += a1      // p01
                    r_s3 := r_s4
                    r_s3 += t1
                    r_s3 += a3      // p11

                    // Bilinear sample channels 0 (R), 1 (G), 2 (B), 3 (A)
                    // a2 = fu, a4 = ifu, r_s4 = fv, r_s5 = ifv
                    r_s4 = mem64[stack + frame.fv]
                    r_s5 = mem64[stack + frame.ifv]

                    // Channel 0 (R)
                    t0 = mem8[r_s0]
                    t0 *= a4
                    t1 = mem8[r_s1]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2]
                    a0 *= a4
                    a1 = mem8[r_s3]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.tr] = t0

                    // Channel 1 (G)
                    t0 = mem8[r_s0 + 1]
                    t0 *= a4
                    t1 = mem8[r_s1 + 1]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2 + 1]
                    a0 *= a4
                    a1 = mem8[r_s3 + 1]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.tg] = t0

                    // Channel 2 (B)
                    t0 = mem8[r_s0 + 2]
                    t0 *= a4
                    t1 = mem8[r_s1 + 2]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2 + 2]
                    a0 *= a4
                    a1 = mem8[r_s3 + 2]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.tb] = t0

                    // Channel 3 (A = true Euclidean SDF)
                    t0 = mem8[r_s0 + 3]
                    t0 *= a4
                    t1 = mem8[r_s1 + 3]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2 + 3]
                    a0 *= a4
                    a1 = mem8[r_s3 + 3]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.ta] = t0

                    // med = _med3_u32(tr, tg, tb)
                    a0 = mem64[stack + frame.tr]
                    a1 = mem64[stack + frame.tg]
                    a2 = mem64[stack + frame.tb]
                    invoke _med3_u32

                    // True-SDF A channel safety gate
                    t0 = mem64[stack + frame.ta]
                    movi @t1, 6291456
                    if t0 <u t1 then
                        res := t0
                    else
                        movi @t1, 10420224
                        if t0 >u t1 then
                            res := t0
                        end
                    end

                    // sd_q8 = sdiv64((med - 8355840) * sd_scale_q8, 16711680)
                    movi @t0, 8355840
                    a0 := res
                    a0 -= t0
                    t1 = mem64[stack + frame.sd_scale_q8]
                    a0 *= t1
                    movi @a1, 16711680
                    invoke math.divide_signed_64
                    res += 128
                    if res <s 0 then
                        res = 0
                    elseif res >s 255 then
                        res = 255
                    end

                    t0 = mem64[stack + frame.dst_mask]
                    t1 = mem64[stack + frame.drow]
                    t0 += t1
                    t1 = mem64[stack + frame.col]
                    mem8[t0 + t1] = res:32

                    t0 = mem64[stack + frame.u_q8]
                    a0 = mem64[stack + frame.step_q8]
                    t0 += a0
                    mem64[stack + frame.u_q8] = t0
                    t1 += 1
                    mem64[stack + frame.col] = t1
                end

                t0 = mem64[stack + frame.v_q8]
                a0 = mem64[stack + frame.step_q8]
                t0 += a0
                mem64[stack + frame.v_q8] = t0
                t1 = mem64[stack + frame.row]
                t1 += 1
                mem64[stack + frame.row] = t1
            end

            // Populate CacheSlot & increment msdf_rasts
            a1 = mem64[stack + frame.slot]
            t0 = mem64[stack + frame.mask_off]
            mem32[a1 + CacheSlot.mask_off] = t0:32
            t0 = mem64[stack + frame.out_w]
            mem16[a1 + CacheSlot.w] = t0:32
            mem16[a1 + CacheSlot.stride] = t0:32
            t0 = mem64[stack + frame.out_h]
            mem16[a1 + CacheSlot.h] = t0:32
            t0 = mem64[stack + frame.px0]
            mem16[a1 + CacheSlot.bear_x] = t0:32
            t0 = mem64[stack + frame.py_top]
            mem16[a1 + CacheSlot.bear_y] = t0:32
            t0 = MODE_GRAY
            mem8[a1 + CacheSlot.mode] = t0:32
            t0 = 1
            mem8[a1 + CacheSlot.valid] = t0:32

            a0 = mem64[stack + frame.svc]
            t0:32 = mem32[a0 + Service.msdf_rasts]
            t0 += 1
            mem32[a0 + Service.msdf_rasts] = t0:32
            res = 1
        .done:
        end
        ret
    end

// _get_glyph_slot(arg0=service, arg1=req) -> ret0=slot_ptr
_get_glyph_slot:
    do
        let svc_in @ abi.arg0, req_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, req: u64, key: u64, slot_ptr: u64), align 16
            let key_r @ abi.s0, h_r @ abi.s1, slots @ abi.s2, probe @ abi.s3, victim @ abi.s4, best_lru @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.req] = req_in

            // Build 64-bit cache key:
            //   bits 0..3:   face (4b)
            //   bits 4..5:   mode (2b)
            //   bits 6..7:   phase (2b)
            //   bits 8..12:  flags & (NO_HINT|NO_DARKEN|FORCE_MSDF)
            //   bits 16..31: ppem_q6 (16b)
            //   bits 32..47: pgid (16b)
            key_r:32 = mem32[req_in + RastRequest.face]
            key_r &= 15
            t0:32 = mem32[req_in + RastRequest.mode]
            t0 &= 3
            t0 <<= 4
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.phase]
            t0 &= 3
            t0 <<= 6
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.flags]
            movi @t1, FLAG_NO_HINT | FLAG_NO_DARKEN | FLAG_FORCE_MSDF
            t0 &= t1
            t0 &= 31
            t0 <<= 8
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.ppem_q6]
            t0 &= 0xFFFF
            t0 <<= 16
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.pgid]
            t0 &= 0xFFFF
            t0 <<= 32
            key_r |= t0
            mem64[stack + frame.key] = key_r

            // Knuth 64-bit Fibonacci hash into 2048 slots, 4-way LRU probe
            movi @t0, 11400714819323198485
            h_r := key_r
            h_r *= t0
            h_r >>= 53
            h_r &= CACHE_MASK

            slots = mem64[svc_in + Service.cache_ptr]
            probe = 0
            victim := h_r
            movi @best_lru, 0xFFFFFFFF

            while probe <u 4 do
                t0 := h_r
                t0 += probe
                t0 &= CACHE_MASK
                t1 := t0
                t1 <<= 5            // * 32 (CacheSlot.SIZE)
                a0 := slots
                a0 += t1

                a1 = mem8[a0 + CacheSlot.valid]
                if a1 ~= 0 then
                    a2 = mem64[a0 + CacheSlot.key]
                    if a2 == key_r then
                        // Cache hit! Update LRU tick & hits counter
                        a1 = mem64[stack + frame.svc]
                        t0:32 = mem32[a1 + Service.hits]
                        t0 += 1
                        mem32[a1 + Service.hits] = t0:32
                        t0:32 = mem32[a1 + Service.lru_clock]
                        t0 += 1
                        mem32[a1 + Service.lru_clock] = t0:32
                        mem32[a0 + CacheSlot.lru_tick] = t0:32
                        res := a0
                        goto .done
                    end
                    // Track least-recently-used slot across the 4-way set
                    a2:32 = mem32[a0 + CacheSlot.lru_tick]
                    if a2 <u best_lru then
                        best_lru := a2
                        victim := t0
                    end
                else
                    victim := t0
                    break
                end
                probe += 1
            end

            // Cache miss: populate victim slot
            a0 = mem64[stack + frame.svc]
            t0:32 = mem32[a0 + Service.misses]
            t0 += 1
            mem32[a0 + Service.misses] = t0:32

            victim <<= 5
            slots += victim
            mem64[stack + frame.slot_ptr] = slots
            t0 = 0
            mem8[slots + CacheSlot.valid] = t0:32
            mem64[slots + CacheSlot.key] = key_r

            // Choose MTSDF for display sizes (>= 28 ppem) or FLAG_FORCE_MSDF in grayscale mode
            t0 = 0
            a2 = mem64[stack + frame.req]
            t1:32 = mem32[a2 + RastRequest.mode]
            if t1 == MODE_GRAY then
                a0:32 = mem32[a2 + RastRequest.flags]
                a0 &= FLAG_FORCE_MSDF
                if a0 ~= 0 then
                    t0 = 1
                else
                    a1:32 = mem32[a2 + RastRequest.ppem_q6]
                    movi @a2, MSDF_THRESHOLD_Q6
                    if a1 >=u a2 then
                        t0 = 1
                    end
                end
            end

            if t0 ~= 0 then
                a0 = mem64[stack + frame.svc]
                a1 = mem64[stack + frame.req]
                a2 := slots
                invoke _raster_msdf_to_slot
                if res ~= 0 then
                    goto .commit_key
                end
            end

            a0 = mem64[stack + frame.svc]
            a1 = mem64[stack + frame.req]
            a2 := slots
            invoke _raster_outline_to_slot
            if res ~= 0 then
                goto .commit_key
            end

            // Fallback empty slot if rasterization exceeded limits
            t0 = 0
            mem16[slots + CacheSlot.w] = t0:32
            mem16[slots + CacheSlot.h] = t0:32
            t0 = 1
            mem8[slots + CacheSlot.valid] = t0:32

        .commit_key:
            // Re-stamp key & lru_tick AFTER rasterization (in case arena wrap cleared cache slots!)
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.key]
            mem64[slots + CacheSlot.key] = t0
            t1:32 = mem32[a0 + Service.lru_clock]
            t1 += 1
            mem32[a0 + Service.lru_clock] = t1:32
            mem32[slots + CacheSlot.lru_tick] = t1:32
            res := slots
        .done:
        end
        ret
    end

// _blit_glyph_linear(arg0=service, arg1=surf, arg2=gx, arg3=gy, arg4=slot, arg5=fg_argb)
// Reuses color.to_linear12 / color.from_linear12 (and color.blend_linear_over for translucent dst).
_blit_glyph_linear:
    do
        let svc_in @ abi.arg0, surf_in @ abi.arg1, gx_in @ abi.arg2, gy_in @ abi.arg3, slot_in @ abi.arg4, fg_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Early checks: non-empty glyph, non-zero fg alpha, valid surface
        t0 = mem16[slot_in + CacheSlot.w]
        if t0 == 0 then
            ret
        end
        t1 = mem16[slot_in + CacheSlot.h]
        if t1 == 0 then
            ret
        end
        fg_in:32 := fg_in:32
        t0 := fg_in
        t0 >>= 24
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, surf: u64, slot: u64, surf_pix: u64, fb_stride: u64, gx: u64, gy: u64, x0: u64, y0: u64, x1: u64, y1: u64, fg_a: u64, fg_opaque: u64, ls_r: u64, ls_g: u64, ls_b: u64, cc_row: u64, use_cc: u64, mask_base: u64, m_stride: u64, mode: u64, py: u64, mrow: u64, drow: u64, out_px: u64, cr: u64, cg: u64, cb: u64), align 16
            let px @ abi.s0, x1_r @ abi.s1, dp @ abi.s2, cov_r @ abi.s3, m_ptr @ abi.s4, d_ptr @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.surf] = surf_in
            mem64[stack + frame.slot] = slot_in
            dp := fg_in

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .done
            end
            mem64[stack + frame.surf_pix] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            t1:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 == 0 then
                goto .done
            end
            if t0 <u t1 then
                goto .done
            end
            mem64[stack + frame.fb_stride] = t0

            // Clamp surface clip bounds against [0..width] x [0..height]
            gx_in <<= 32
            gx_in >>>= 32
            gy_in <<= 32
            gy_in >>>= 32
            mem64[stack + frame.gx] = gx_in
            mem64[stack + frame.gy] = gy_in

            // x0 = max(gx, max(0, clip_x0))
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if gx_in >s t0 then
                t0 := gx_in
            end
            mem64[stack + frame.x0] = t0

            // x1 = min(gx + gw, min(width, clip_x1))
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            px:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 >s px then
                t1 := px
            end
            px = mem16[slot_in + CacheSlot.w]
            px += gx_in
            if px <s t1 then
                t1 := px
            end
            if t0 >=s t1 then
                goto .done
            end
            mem64[stack + frame.x1] = t1

            // y0 = max(gy, max(0, clip_y0))
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if gy_in >s t0 then
                t0 := gy_in
            end
            mem64[stack + frame.y0] = t0

            // y1 = min(gy + gh, min(height, clip_y1))
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            px:32 = mem32[surf_in + blit.BlitSurface.height]
            if t1 >s px then
                t1 := px
            end
            px = mem16[slot_in + CacheSlot.h]
            px += gy_in
            if px <s t1 then
                t1 := px
            end
            if t0 >=s t1 then
                goto .done
            end
            mem64[stack + frame.y1] = t1

            // Save mask metadata & fg color info
            t0 = mem16[slot_in + CacheSlot.stride]
            mem64[stack + frame.m_stride] = t0
            t0 = mem8[slot_in + CacheSlot.mode]
            mem64[stack + frame.mode] = t0

            t0 = mem64[svc_in + Service.cache_ptr]
            movi @t1, OFF_ARENA
            t0 += t1
            t1:32 = mem32[slot_in + CacheSlot.mask_off]
            t0 += t1
            mem64[stack + frame.mask_base] = t0

            t0 := dp
            t0 >>= 24
            t0 &= 0xFF
            mem64[stack + frame.fg_a] = t0
            t1 = 0
            if t0 == 255 then
                t1 = 1
            end
            mem64[stack + frame.use_cc] = t1

            movi @t0, 0x00FFFFFF
            t1 := dp
            t1 &= t0
            movi @t0, 0xFF000000
            t1 |= t0
            mem64[stack + frame.fg_opaque] = t1

            // Linearize foreground R, G, B via color.to_linear12
            a0 := dp
            a0 >>= 16
            a0 &= 0xFF
            invoke color.to_linear12
            mem64[stack + frame.ls_r] = res
            cov_r := res

            a0 := dp
            a0 >>= 8
            a0 &= 0xFF
            invoke color.to_linear12
            mem64[stack + frame.ls_g] = res
            px := res

            a0 := dp
            a0 &= 0xFF
            invoke color.to_linear12
            mem64[stack + frame.ls_b] = res

            // Select perceptual contrast compensation bucket from linear luminance
            // luma12 = (ls_r * 54 + ls_g * 183 + ls_b * 19) >> 8; bucket = min(7, luma12 >> 9)
            t0 = 54
            cov_r *= t0
            t0 = 183
            px *= t0
            cov_r += px
            t0 = 19
            res *= t0
            cov_r += res
            cov_r >>= 17            // (>> 8) >> 9
            if cov_r >u 7 then
                cov_r = 7
            end
            cov_r <<= 8             // * 256
            t0 = mem64[stack + frame.svc]
            t0 = mem64[t0 + Service.cc_ptr]
            t0 += cov_r
            mem64[stack + frame.cc_row] = t0

            t0 = mem64[stack + frame.y0]
            mem64[stack + frame.py] = t0
            x1_r = mem64[stack + frame.x1]

            t1 = mem64[stack + frame.mode]
            if t1 == MODE_LCD_RGB then
                // ---- 3x RGB LCD Subpixel AA Linear-Light Blitter ----
                while t0 == t0 do
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.y1]
                    if t0 >=s t1 then
                        break
                    end
                    // m_ptr = mask_base + (py - gy) * m_stride
                    t1 = mem64[stack + frame.gy]
                    t0 -= t1
                    t1 = mem64[stack + frame.m_stride]
                    t0 *= t1
                    m_ptr = mem64[stack + frame.mask_base]
                    m_ptr += t0

                    // d_ptr = surf_pix + py * fb_stride * 4
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.fb_stride]
                    t0 *= t1
                    t0 <<= 2
                    d_ptr = mem64[stack + frame.surf_pix]
                    d_ptr += t0

                    px = mem64[stack + frame.x0]
                    while px <s x1_r do
                        t0 := px
                        t1 = mem64[stack + frame.gx]
                        t0 -= t1
                        t1 := t0
                        t0 <<= 1
                        t0 += t1            // (px - gx) * 3
                        t0 += m_ptr

                        a0 = mem8[t0]       // cr
                        a1 = mem8[t0 + 1]   // cg
                        a2 = mem8[t0 + 2]   // cb
                        t1 := a0
                        t1 |= a1
                        t1 |= a2
                        if t1 ~= 0 then
                            t0 = mem64[stack + frame.use_cc]
                            if t0 ~= 0 then
                                if a0 == 255 then
                                    if a1 == 255 then
                                        if a2 == 255 then
                                            t0 = mem64[stack + frame.fg_opaque]
                                            mem32[d_ptr + px * 4] = t0:32
                                            px += 1
                                            continue
                                        end
                                    end
                                end
                                t1 = mem64[stack + frame.cc_row]
                                a0 = mem8[t1 + a0]
                                a1 = mem8[t1 + a1]
                                a2 = mem8[t1 + a2]
                            else
                                t1 = mem64[stack + frame.fg_a]
                                a0 *= t1
                                a0 += 128
                                a0 >>= 8
                                a1 *= t1
                                a1 += 128
                                a1 >>= 8
                                a2 *= t1
                                a2 += 128
                                a2 >>= 8
                            end
                            mem64[stack + frame.cr] = a0
                            mem64[stack + frame.cg] = a1
                            mem64[stack + frame.cb] = a2

                            dp:32 = mem32[d_ptr + px * 4]
                            movi @t0, 0xFF000000
                            mem64[stack + frame.out_px] = t0

                            // Red channel
                            a0 := dp
                            a0 >>= 16
                            a0 &= 0xFF
                            invoke color.to_linear12
                            t0 = mem64[stack + frame.ls_r]
                            t0 -= res
                            t1 = mem64[stack + frame.cr]
                            a1 := t1
                            a1 >>= 7
                            t1 += a1
                            t0 *= t1
                            t0 += 128
                            t0 >>>= 8
                            res += t0
                            if res <s 0 then
                                res = 0
                            elseif res >s 4095 then
                                res = 4095
                            end
                            a0 := res
                            invoke color.from_linear12
                            res <<= 16
                            t0 = mem64[stack + frame.out_px]
                            t0 |= res
                            mem64[stack + frame.out_px] = t0

                            // Green channel
                            a0 := dp
                            a0 >>= 8
                            a0 &= 0xFF
                            invoke color.to_linear12
                            t0 = mem64[stack + frame.ls_g]
                            t0 -= res
                            t1 = mem64[stack + frame.cg]
                            a1 := t1
                            a1 >>= 7
                            t1 += a1
                            t0 *= t1
                            t0 += 128
                            t0 >>>= 8
                            res += t0
                            if res <s 0 then
                                res = 0
                            elseif res >s 4095 then
                                res = 4095
                            end
                            a0 := res
                            invoke color.from_linear12
                            res <<= 8
                            t0 = mem64[stack + frame.out_px]
                            t0 |= res
                            mem64[stack + frame.out_px] = t0

                            // Blue channel
                            a0 := dp
                            a0 &= 0xFF
                            invoke color.to_linear12
                            t0 = mem64[stack + frame.ls_b]
                            t0 -= res
                            t1 = mem64[stack + frame.cb]
                            a1 := t1
                            a1 >>= 7
                            t1 += a1
                            t0 *= t1
                            t0 += 128
                            t0 >>>= 8
                            res += t0
                            if res <s 0 then
                                res = 0
                            elseif res >s 4095 then
                                res = 4095
                            end
                            a0 := res
                            invoke color.from_linear12
                            t0 = mem64[stack + frame.out_px]
                            t0 |= res
                            mem32[d_ptr + px * 4] = t0:32
                        end
                        px += 1
                    end
                    t0 = mem64[stack + frame.py]
                    t0 += 1
                    mem64[stack + frame.py] = t0
                end
            else
                // ---- Grayscale AA Default Linear-Light Blitter ----
                while t0 == t0 do
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.y1]
                    if t0 >=s t1 then
                        break
                    end
                    t1 = mem64[stack + frame.gy]
                    t0 -= t1
                    t1 = mem64[stack + frame.m_stride]
                    t0 *= t1
                    m_ptr = mem64[stack + frame.mask_base]
                    m_ptr += t0

                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.fb_stride]
                    t0 *= t1
                    t0 <<= 2
                    d_ptr = mem64[stack + frame.surf_pix]
                    d_ptr += t0

                    px = mem64[stack + frame.x0]
                    while px <s x1_r do
                        t0 := px
                        t1 = mem64[stack + frame.gx]
                        t0 -= t1
                        cov_r = mem8[m_ptr + t0]
                        if cov_r ~= 0 then
                            t0 = mem64[stack + frame.use_cc]
                            if t0 ~= 0 then
                                if cov_r == 255 then
                                    t0 = mem64[stack + frame.fg_opaque]
                                    mem32[d_ptr + px * 4] = t0:32
                                    px += 1
                                    continue
                                end
                                t1 = mem64[stack + frame.cc_row]
                                cov_r = mem8[t1 + cov_r]
                            else
                                t1 = mem64[stack + frame.fg_a]
                                cov_r *= t1
                                cov_r += 128
                                cov_r >>= 8
                                if cov_r == 0 then
                                    px += 1
                                    continue
                                end
                            end

                            dp:32 = mem32[d_ptr + px * 4]
                            t0 := dp
                            t0 >>= 24
                            if t0 ~= 255 then
                                // Translucent surface target: full Porter-Duff linear-light source-over
                                a0 := dp
                                a1 = mem64[stack + frame.fg_opaque]
                                a2 := cov_r
                                invoke color.blend_linear_over
                                mem32[d_ptr + px * 4] = res:32
                                px += 1
                                continue
                            end

                            // Opaque destination fast path: a256 = cov + (cov >> 7)
                            t0 := cov_r
                            t0 >>= 7
                            cov_r += t0

                            movi @t0, 0xFF000000
                            mem64[stack + frame.out_px] = t0

                            // Red channel
                            a0 := dp
                            a0 >>= 16
                            a0 &= 0xFF
                            invoke color.to_linear12
                            t0 = mem64[stack + frame.ls_r]
                            t0 -= res
                            t0 *= cov_r
                            t0 += 128
                            t0 >>>= 8
                            res += t0
                            if res <s 0 then
                                res = 0
                            elseif res >s 4095 then
                                res = 4095
                            end
                            a0 := res
                            invoke color.from_linear12
                            res <<= 16
                            t0 = mem64[stack + frame.out_px]
                            t0 |= res
                            mem64[stack + frame.out_px] = t0

                            // Green channel
                            a0 := dp
                            a0 >>= 8
                            a0 &= 0xFF
                            invoke color.to_linear12
                            t0 = mem64[stack + frame.ls_g]
                            t0 -= res
                            t0 *= cov_r
                            t0 += 128
                            t0 >>>= 8
                            res += t0
                            if res <s 0 then
                                res = 0
                            elseif res >s 4095 then
                                res = 4095
                            end
                            a0 := res
                            invoke color.from_linear12
                            res <<= 8
                            t0 = mem64[stack + frame.out_px]
                            t0 |= res
                            mem64[stack + frame.out_px] = t0

                            // Blue channel
                            a0 := dp
                            a0 &= 0xFF
                            invoke color.to_linear12
                            t0 = mem64[stack + frame.ls_b]
                            t0 -= res
                            t0 *= cov_r
                            t0 += 128
                            t0 >>>= 8
                            res += t0
                            if res <s 0 then
                                res = 0
                            elseif res >s 4095 then
                                res = 4095
                            end
                            a0 := res
                            invoke color.from_linear12
                            t0 = mem64[stack + frame.out_px]
                            t0 |= res
                            mem32[d_ptr + px * 4] = t0:32
                        end
                        px += 1
                    end
                    t0 = mem64[stack + frame.py]
                    t0 += 1
                    mem64[stack + frame.py] = t0
                end
            end
        .done:
        end
        ret
    end

// ============================================================================
// Public API
// ============================================================================

// init(arg0=service, arg1=pack_ptr, arg2=pack_len, arg3=cache_ptr, arg4=cache_cap) -> ret0=err (0=OK)
init:
    do
        let svc_in @ abi.arg0, pack_in @ abi.arg1, plen_in @ abi.arg2, cache_in @ abi.arg3, ccap_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end

        // Clear valid & counters up front so failed init leaves a clean invalid Service
        t0 = 0
        mem32[svc_in + Service.valid] = t0:32
        mem32[svc_in + Service.num_faces] = t0:32
        mem32[svc_in + Service.hits] = t0:32
        mem32[svc_in + Service.misses] = t0:32
        mem32[svc_in + Service.outline_rasts] = t0:32
        mem32[svc_in + Service.msdf_rasts] = t0:32
        mem32[svc_in + Service.resets] = t0:32
        mem32[svc_in + Service.arena_pos] = t0:32
        mem32[svc_in + Service.lru_clock] = t0:32
        movi @t1, 0xFFFFFFFF
        mem32[svc_in + Service.msdf_cur_face] = t1:32
        mem32[svc_in + Service.msdf_cur_cid] = t1:32
        mem32[svc_in + Service.msdf_cur_len] = t0:32

        if pack_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        if cache_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        movi @t0, MIN_CACHE_BYTES
        if ccap_in <u t0 then
            res = ERR_CACHE_TOO_SMALL
            ret
        end
        if plen_in <u 64 then
            res = ERR_BAD_PACK
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, pack: u64, plen: u64, cache: u64, ccap: u64, tot_len: u64, dir_off: u64, lut_off: u64, nfaces: u64, fi: u64, foff: u64, flen: u64, fb: u64, num_g: u64, nL: u64, nR: u64), align 16
            let pack_r @ abi.s0, fb_r @ abi.s1, flen_r @ abi.s2, fi_r @ abi.s3, tmp_r @ abi.s4, tmp2_r @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.pack] = pack_in
            mem64[stack + frame.plen] = plen_in
            mem64[stack + frame.cache] = cache_in
            mem64[stack + frame.ccap] = ccap_in
            pack_r := pack_in

            // Validate GFNT1 header: magic ("GFNT"), version (1), nfaces (1..MAX_FACES), total_bytes, dir_off, lut_off
            a0 := pack_r
            a1 = 0
            invoke math.read_le32_u
            movi @t0, GFNT_MAGIC_LE
            if res ~= t0 then
                res = ERR_BAD_PACK
                goto .done
            end

            a0 := pack_r
            a1 = 4
            invoke math.read_le16_u
            if res ~= GFNT_VERSION then
                res = ERR_BAD_PACK
                goto .done
            end

            a0 := pack_r
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = ERR_BAD_PACK
                goto .done
            end
            if res >u MAX_FACES then
                res = ERR_BAD_PACK
                goto .done
            end
            mem64[stack + frame.nfaces] = res

            a0 := pack_r
            a1 = 8
            invoke math.read_le32_u
            if res <u 64 then
                res = ERR_BAD_PACK
                goto .done
            end
            t0 = mem64[stack + frame.plen]
            if res >u t0 then
                res = ERR_BAD_PACK
                goto .done
            end
            mem64[stack + frame.tot_len] = res

            a0 := pack_r
            a1 = 12
            invoke math.read_le32_u
            mem64[stack + frame.dir_off] = res
            t0 = mem64[stack + frame.nfaces]
            t0 <<= 4                // nfaces * 16
            t0 += res
            t1 = mem64[stack + frame.tot_len]
            if t0 >u t1 then
                res = ERR_BAD_PACK
                goto .done
            end

            a0 := pack_r
            a1 = 16
            invoke math.read_le32_u
            if res == 0 then
                res = ERR_BAD_PACK
                goto .done
            end
            mem64[stack + frame.lut_off] = res
            movi @t0, GFNT_LUT_BYTES
            t0 += res
            t1 = mem64[stack + frame.tot_len]
            if t0 >u t1 then
                res = ERR_BAD_PACK
                goto .done
            end

            // Validate every face directory entry and internal face section table bounds!
            fi_r = 0
            t0 = mem64[stack + frame.nfaces]
            while fi_r <u t0 do

                // Read face_off, face_len from directory
                a0 := pack_r
                a1 = mem64[stack + frame.dir_off]
                t0 := fi_r
                t0 <<= 4
                a1 += t0
                invoke math.read_le32_u
                mem64[stack + frame.foff] = res
                tmp_r := res

                a0 := pack_r
                a1 = mem64[stack + frame.dir_off]
                t0 := fi_r
                t0 <<= 4
                a1 += t0
                a1 += 4
                invoke math.read_le32_u
                if res <u 64 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                flen_r := res
                mem64[stack + frame.flen] = res

                t0 := tmp_r
                t0 += flen_r
                t1 = mem64[stack + frame.tot_len]
                if t0 >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                fb_r := pack_r
                fb_r += tmp_r
                mem64[stack + frame.fb] = fb_r

                // Store validated face offset & length into Service
                a0 = mem64[stack + frame.svc]
                t0 := a0
                t0 += Service.face_offs
                mem32[t0 + fi_r * 4] = tmp_r:32
                t0 := a0
                t0 += Service.face_lens
                mem32[t0 + fi_r * 4] = flen_r:32

                // Check upem (+6) > 0 and num_g (+20) > 0
                a0 := fb_r
                a1 = 6
                invoke math.read_le16_u
                if res == 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                a0 := fb_r
                a1 = 20
                invoke math.read_le16_u
                if res == 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.num_g] = res

                // Validate cmap section (+32): cmap_off >= 64, +516 + ext_cnt*8 <= flen
                a0 := fb_r
                a1 = 32
                invoke math.read_le32_u
                if res <u 64 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                tmp_r := res
                t0 := tmp_r
                t0 += 516
                if t0 >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 := tmp_r
                a1 += 512
                invoke math.read_le16_u
                res <<= 3
                res += tmp_r
                res += 516
                if res >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Validate metrics section (+36): metrics_off >= 64, + num_g*32 <= flen
                a0 := fb_r
                a1 = 36
                invoke math.read_le32_u
                if res <u 64 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 = mem64[stack + frame.num_g]
                t0 <<= 5
                res += t0
                if res >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Validate kern section (+40): kern_off >= 64, + 2*c_stride + nL*nR*2 <= flen
                a0 := fb_r
                a1 = 26
                invoke math.read_le16_u
                mem64[stack + frame.nL] = res
                a0 := fb_r
                a1 = 28
                invoke math.read_le16_u
                mem64[stack + frame.nR] = res

                a0 := fb_r
                a1 = 40
                invoke math.read_le32_u
                if res <u 64 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                tmp_r := res
                t0 = mem64[stack + frame.num_g]
                t0 += 3
                t0 >>= 2
                t0 <<= 3            // 2 * c_stride
                tmp_r += t0
                t0 = mem64[stack + frame.nL]
                t1 = mem64[stack + frame.nR]
                t0 *= t1
                t0 <<= 1
                tmp_r += t0
                if tmp_r >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Validate outline section (+44): 64 <= outline_off <= flen
                a0 := fb_r
                a1 = 44
                invoke math.read_le32_u
                if res <u 64 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                if res >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Validate optional MTSDF section (+48, +52)
                a0 := fb_r
                a1 = 48
                invoke math.read_le32_u
                if res ~= 0 then
                    tmp_r := res
                    if tmp_r <u 64 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    a0 := fb_r
                    a1 = 52
                    invoke math.read_le32_u
                    tmp2_r := res
                    t0 := tmp_r
                    t0 += tmp2_r
                    if t0 >u flen_r then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp2_r >=u 4 then
                        a0 := fb_r
                        a1 := tmp_r
                        invoke math.read_le32_u
                        t0 := res
                        t0 <<= 3
                        t1 := res
                        t1 <<= 2
                        t0 += t1
                        t0 += 4
                        if t0 >u tmp2_r then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                    end
                end

                fi_r += 1
                t0 = mem64[stack + frame.nfaces]
            end

            // Commit initialized Service state
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.pack]
            mem64[a0 + Service.pack_ptr] = t0
            t1 = mem64[stack + frame.plen]
            mem64[a0 + Service.pack_len] = t1
            t1 = mem64[stack + frame.cache]
            mem64[a0 + Service.cache_ptr] = t1
            t1 = mem64[stack + frame.ccap]
            mem64[a0 + Service.cache_cap] = t1

            // cc_ptr = pack_ptr + lut_off + GFNT_CC_OFFSET
            t1 = mem64[stack + frame.lut_off]
            t0 += t1
            movi @t1, GFNT_CC_OFFSET
            t0 += t1
            mem64[a0 + Service.cc_ptr] = t0

            t0 = mem64[stack + frame.nfaces]
            mem32[a0 + Service.num_faces] = t0:32

            t0 = mem64[stack + frame.ccap]
            movi @t1, OFF_ARENA
            t0 -= t1
            movi @t1, 0xFFFFFFFF
            if t0 >u t1 then
                t0 := t1
            end
            mem32[a0 + Service.arena_cap] = t0:32

            invoke _clear_cache_slots

            a0 = mem64[stack + frame.svc]
            t0 = 1
            mem32[a0 + Service.valid] = t0:32
            res = OK
        .done:
        end
        ret
    end

// reset_cache(arg0=service)
reset_cache:
    do
        let svc @ abi.arg0
        if svc == 0 then
            ret
        end
        tail_invoke _clear_cache_slots
    end

// line_metrics(arg0=service, arg1=face, arg2=ppem_q6, arg3=out_metrics) -> ret0=err (0=OK)
line_metrics:
    do
        let svc_in @ abi.arg0, face_in @ abi.arg1, ppem_in @ abi.arg2, out_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        if out_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            res = ERR_NOT_INITIALIZED
            ret
        end
        face_in:32 := face_in:32
        t0:32 = mem32[svc_in + Service.num_faces]
        if face_in >=u t0 then
            res = ERR_INVALID_FACE
            ret
        end
        ppem_in:32 := ppem_in:32
        if ppem_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let fb @ abi.s0, out_m @ abi.s1, scale16 @ abi.s2, asc_px @ abi.s3, desc_px @ abi.s4, ppem @ abi.s5

            out_m := out_in
            ppem := ppem_in

            a0 := svc_in
            a1 := face_in
            invoke _face_slice
            fb := res

            // scale16 = (ppem_q6 << 16) / upem
            a0 := fb
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            a1 := res
            a0 := ppem
            a0 <<= 16
            invoke math.divide_unsigned_64
            scale16 := res

            // ascent_px = (((asc * scale16) >>> 16) + 32) >>> 6
            a0 := fb
            a1 = 8
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            asc_px := res
            mem32[out_m + LineMetrics.ascent_px] = asc_px:32

            // descent_px = ((((-desc) * scale16) >>> 16) + 32) >>> 6
            a0 := fb
            a1 = 10
            invoke math.read_le16_s
            res = -res
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            desc_px := res
            mem32[out_m + LineMetrics.descent_px] = desc_px:32

            // line_h_px = ascent_px + descent_px + lg_px
            a0 := fb
            a1 = 12
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            res += asc_px
            res += desc_px
            mem32[out_m + LineMetrics.line_h_px] = res:32

            // x_height = (((xh * scale16) >>> 16) + 40) >>> 6
            a0 := fb
            a1 = 14
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 40
            res >>>= 6
            mem32[out_m + LineMetrics.x_height] = res:32

            // cap_height = (((cap * scale16) >>> 16) + 32) >>> 6
            a0 := fb
            a1 = 16
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            mem32[out_m + LineMetrics.cap_height] = res:32

            // mono_adv: reference advance of 'M' (cp 77), clamped >= 4
            a0 := fb
            a1 = 77
            invoke _cmap_lookup
            asc_px := res           // g_m

            a0 := fb
            a1 = 36
            invoke math.read_le32_u
            asc_px <<= 5
            a1 := res
            a1 += asc_px
            a0 := fb
            invoke math.read_le16_u
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            if res <s 4 then
                res = 4
            end
            mem32[out_m + LineMetrics.mono_adv] = res:32
            res = OK
        end
        ret
    end

// measure_text(arg0=service, arg1=params, arg2=text_ptr, arg3=text_len) -> ret0=width_q6 (i32)
measure_text:
    do
        let svc_in @ abi.arg0, par_in @ abi.arg1, txt_in @ abi.arg2, len_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0, adv @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = 0
            ret
        end
        if par_in == 0 then
            res = 0
            ret
        end
        if txt_in == 0 then
            res = 0
            ret
        end
        if len_in == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[par_in + DrawParams.ppem_q6]
        if t0 == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(txt: u64, len: u64, met_base: u64, s16: u64, flags: u64, cell_w: u64, use_kern: u64, count_g: u64, ppem_q6: u64), align 16
            let fb @ abi.s0, pos @ abi.s1, pen_fu @ abi.s2, prev_g @ abi.s3, cur_g @ abi.s4, cp_r @ abi.s5

            mem64[stack + frame.txt] = txt_in
            mem64[stack + frame.len] = len_in
            mem64[stack + frame.ppem_q6] = t0
            t0:32 = mem32[par_in + DrawParams.flags]
            mem64[stack + frame.flags] = t0
            t1:32 = mem32[par_in + DrawParams.cell_w]
            t1 <<= 32
            t1 >>>= 32
            mem64[stack + frame.cell_w] = t1

            t1 = 1
            fb := t0
            movi @pos, FLAG_NO_KERN | FLAG_MONO_GRID
            fb &= pos
            if fb ~= 0 then
                t1 = 0
            end
            mem64[stack + frame.use_kern] = t1

            // Resolve face base
            a0 := svc_in
            a1:32 = mem32[par_in + DrawParams.face]
            invoke _face_slice
            fb := res

            // s16 = (ppem_q6 << 16) / upem
            a0 := fb
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            a1 := res
            a0 = mem64[stack + frame.ppem_q6]
            a0 <<= 16
            invoke math.divide_unsigned_64
            mem64[stack + frame.s16] = res

            a0 := fb
            a1 = 36
            invoke math.read_le32_u
            mem64[stack + frame.met_base] = res

            pen_fu = 0
            movi @prev_g, 0xFFFFFFFF
            pos = 0
            t0 = 0
            mem64[stack + frame.count_g] = t0

            t0 = mem64[stack + frame.len]
            while pos <u t0 do
                a0 = mem64[stack + frame.txt]
                t1 = mem8[a0 + pos]
                if t1 == 0 then
                    break
                end
                a1 := pos
                a2 := t0
                invoke _decode_utf8
                cp_r := res
                pos += adv

                a0 := fb
                a1 := cp_r
                invoke _cmap_lookup
                cur_g := res

                t0 = mem64[stack + frame.flags]
                t0 &= FLAG_MONO_GRID
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.count_g]
                    t1 += 1
                    mem64[stack + frame.count_g] = t1
                else
                    t0 = mem64[stack + frame.use_kern]
                    if t0 ~= 0 then
                        movi @t1, 0xFFFFFFFF
                        if prev_g ~= t1 then
                            a0 := fb
                            a1 := prev_g
                            a2 := cur_g
                            invoke _kern_lookup
                            pen_fu += res
                        end
                    end
                    a0 := fb
                    a1 := cur_g
                    a1 <<= 5
                    t0 = mem64[stack + frame.met_base]
                    a1 += t0
                    invoke math.read_le16_u
                    pen_fu += res
                end
                prev_g := cur_g
                t0 = mem64[stack + frame.len]
            end

            t0 = mem64[stack + frame.flags]
            t0 &= FLAG_MONO_GRID
            if t0 ~= 0 then
                res = mem64[stack + frame.count_g]
                t1 = mem64[stack + frame.cell_w]
                res *= t1
                res <<= 6
            else
                t1 = mem64[stack + frame.s16]
                res := pen_fu
                res *= t1
                res >>>= 16
            end
        end
        ret
    end

// draw_text(arg0=service, arg1=surf, arg2=params, arg3=text_ptr, arg4=text_len) -> ret0=end_x_q6 (i32)
draw_text:
    do
        let svc_in @ abi.arg0, surf_in @ abi.arg1, par_in @ abi.arg2, txt_in @ abi.arg3, len_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, ret_b @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if par_in == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[par_in + DrawParams.x_q6]
        t0 <<= 32
        t0 >>>= 32
        if svc_in == 0 then
            res := t0
            ret
        end
        if surf_in == 0 then
            res := t0
            ret
        end
        if txt_in == 0 then
            res := t0
            ret
        end
        if len_in == 0 then
            res := t0
            ret
        end
        t1:32 = mem32[svc_in + Service.valid]
        if t1 == 0 then
            res := t0
            ret
        end
        t1:32 = mem32[par_in + DrawParams.ppem_q6]
        if t1 == 0 then
            res := t0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(req: u8[40], svc: u64, surf: u64, txt: u64, len: u64, face: u64, face_len: u64, ppem_q6: u64, x0_q6: u64, base_y: u64, fg_argb: u64, flags: u64, eff_flags: u64, cell_w: u64, s16: u64, met_base: u64, mode: u64, use_kern: u64, cell_i: u64, cur_x_q6: u64), align 16
            let fb @ abi.s0, pos @ abi.s1, pen_fu @ abi.s2, prev_g @ abi.s3, cur_g @ abi.s4, cp_r @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.surf] = surf_in
            mem64[stack + frame.txt] = txt_in
            mem64[stack + frame.len] = len_in
            mem64[stack + frame.x0_q6] = t0

            // Clamp ppem_q6 >= 8 * 64
            if t1 <u 8 * 64 then
                t1 = 8 * 64
            end
            mem64[stack + frame.ppem_q6] = t1

            t0:32 = mem32[par_in + DrawParams.face]
            mem64[stack + frame.face] = t0
            t0:32 = mem32[par_in + DrawParams.base_y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.base_y] = t0
            t0:32 = mem32[par_in + DrawParams.fg_argb]
            mem64[stack + frame.fg_argb] = t0
            t0:32 = mem32[par_in + DrawParams.flags]
            mem64[stack + frame.flags] = t0
            t0:32 = mem32[par_in + DrawParams.cell_w]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.cell_w] = t0

            // Resolve validated face slice
            a0 := svc_in
            a1 = mem64[stack + frame.face]
            invoke _face_slice
            fb := res
            mem64[stack + frame.face_len] = ret_b

            // s16 = (ppem_q6 << 16) / upem
            a0 := fb
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            a1 := res
            a0 = mem64[stack + frame.ppem_q6]
            a0 <<= 16
            invoke math.divide_unsigned_64
            mem64[stack + frame.s16] = res

            a0 := fb
            a1 = 36
            invoke math.read_le32_u
            mem64[stack + frame.met_base] = res

            // FLAG_TOP_Y: shift base_y down by rounded ascent
            t0 = mem64[stack + frame.flags]
            t0 &= FLAG_TOP_Y
            if t0 ~= 0 then
                a0 := fb
                a1 = 8
                invoke math.read_le16_s
                t1 = mem64[stack + frame.s16]
                res *= t1
                res >>>= 16
                res += 32
                res >>>= 6
                t0 = mem64[stack + frame.base_y]
                t0 += res
                mem64[stack + frame.base_y] = t0
            end

            // Mode selection: grayscale AA default; opt-in LCD RGB only below 28 ppem & without FORCE_MSDF
            t0 = MODE_GRAY
            t1 = mem64[stack + frame.flags]
            a0 := t1
            a0 &= FLAG_LCD_RGB
            if a0 ~= 0 then
                a1 = mem64[stack + frame.ppem_q6]
                movi @a2, MSDF_THRESHOLD_Q6
                if a1 <u a2 then
                    a0 := t1
                    a0 &= FLAG_FORCE_MSDF
                    if a0 == 0 then
                        t0 = MODE_LCD_RGB
                    end
                end
            end
            mem64[stack + frame.mode] = t0

            // Kerning enable
            t0 = 1
            a0 := t1
            movi @a1, FLAG_NO_KERN | FLAG_MONO_GRID
            a0 &= a1
            if a0 ~= 0 then
                t0 = 0
            end
            mem64[stack + frame.use_kern] = t0

            // Polarity-aware optical stem darkening via color.to_linear12:
            // Light text (linear luma >= 1800) uses crisp un-darkened outlines!
            cur_g = mem64[stack + frame.fg_argb]
            a0 := cur_g
            a0 >>= 16
            a0 &= 0xFF
            invoke color.to_linear12
            t0 = 54
            res *= t0
            cp_r := res

            a0 := cur_g
            a0 >>= 8
            a0 &= 0xFF
            invoke color.to_linear12
            t0 = 183
            res *= t0
            cp_r += res

            a0 := cur_g
            a0 &= 0xFF
            invoke color.to_linear12
            t0 = 19
            res *= t0
            cp_r += res
            cp_r >>= 8

            t0 = mem64[stack + frame.flags]
            movi @t1, 1800
            if cp_r >=u t1 then
                t0 |= FLAG_NO_DARKEN
            end
            mem64[stack + frame.eff_flags] = t0

            // Pre-fill constant fields of stack-local RastRequest
            addr_stack @a0, frame.req
            mem64[a0 + RastRequest.fb] = fb
            t0 = mem64[stack + frame.face_len]
            mem32[a0 + RastRequest.face_len] = t0:32
            t0 = mem64[stack + frame.face]
            mem32[a0 + RastRequest.face] = t0:32
            t0 = mem64[stack + frame.ppem_q6]
            mem32[a0 + RastRequest.ppem_q6] = t0:32
            t0 = mem64[stack + frame.mode]
            mem32[a0 + RastRequest.mode] = t0:32
            t0 = mem64[stack + frame.eff_flags]
            mem32[a0 + RastRequest.flags] = t0:32

            pen_fu = 0
            movi @prev_g, 0xFFFFFFFF
            pos = 0
            t0 = 0
            mem64[stack + frame.cell_i] = t0

            t0 = mem64[stack + frame.len]
            while pos <u t0 do
                a0 = mem64[stack + frame.txt]
                t1 = mem8[a0 + pos]
                if t1 == 0 then
                    break
                end
                a1 := pos
                a2 := t0
                invoke _decode_utf8
                cp_r := res
                pos += ret_b

                a0 := fb
                a1 := cp_r
                invoke _cmap_lookup
                cur_g := res

                // Read adv_fu
                a0 := fb
                a1 := cur_g
                a1 <<= 5
                t0 = mem64[stack + frame.met_base]
                a1 += t0
                invoke math.read_le16_u
                a4 := res           // adv_fu

                t0 = mem64[stack + frame.flags]
                t0 &= FLAG_MONO_GRID
                if t0 ~= 0 then
                    // Center glyph horizontally in cell_w without distorting aspect ratio
                    t1 = mem64[stack + frame.s16]
                    a4 *= t1
                    a4 >>>= 16      // adv_q6
                    a0 = mem64[stack + frame.cell_w]
                    a0 <<= 6        // cw_q6
                    a1 = mem64[stack + frame.cell_i]
                    t0 := a1
                    t0 += 1
                    mem64[stack + frame.cell_i] = t0
                    a1 *= a0
                    a0 -= a4
                    a0 >>>= 1
                    a1 += a0
                    t0 = mem64[stack + frame.x0_q6]
                    a1 += t0
                    mem64[stack + frame.cur_x_q6] = a1
                else
                    t0 = mem64[stack + frame.use_kern]
                    if t0 ~= 0 then
                        movi @t1, 0xFFFFFFFF
                        if prev_g ~= t1 then
                            a0 := fb
                            a1 := prev_g
                            a2 := cur_g
                            // Preserve adv_fu across _kern_lookup via cur_x_q6 temp
                            mem64[stack + frame.cur_x_q6] = a4
                            invoke _kern_lookup
                            pen_fu += res
                            a4 = mem64[stack + frame.cur_x_q6]
                        end
                    end
                    t0 := pen_fu
                    t1 = mem64[stack + frame.s16]
                    t0 *= t1
                    t0 >>>= 16
                    t1 = mem64[stack + frame.x0_q6]
                    t0 += t1
                    mem64[stack + frame.cur_x_q6] = t0
                    pen_fu += a4
                end

                if cp_r >u 32 then
                    // Quantize raster origin to 4 subpixel X phases (0, 1/4, 1/2, 3/4 px)
                    t0 = mem64[stack + frame.flags]
                    t0 &= FLAG_MONO_GRID
                    if t0 ~= 0 then
                        a2 = 0      // phase = 0
                        a3 = mem64[stack + frame.cur_x_q6]
                        a3 += 32
                        a3 >>>= 6   // ox
                    else
                        t1 = mem64[stack + frame.cur_x_q6]
                        t1 += 8
                        a2 := t1
                        a2 >>>= 4
                        a2 &= 3     // phase
                        a3 := a2
                        a3 <<= 4
                        t1 -= a3
                        t1 >>>= 6
                        a3 := t1    // ox
                    end
                    mem64[stack + frame.cur_x_q6] = a3

                    addr_stack @a1, frame.req
                    mem32[a1 + RastRequest.pgid] = cur_g:32
                    mem32[a1 + RastRequest.phase] = a2:32
                    a0 = mem64[stack + frame.svc]
                    invoke _get_glyph_slot

                    t0 = mem16[res + CacheSlot.w]
                    if t0 ~= 0 then
                        // gx = ox + bear_x, gy = base_y - bear_y
                        a2 = mem16[res + CacheSlot.bear_x]
                        a2 <<= 48
                        a2 >>>= 48
                        t0 = mem64[stack + frame.cur_x_q6]
                        a2 += t0

                        a3 = mem16[res + CacheSlot.bear_y]
                        a3 <<= 48
                        a3 >>>= 48
                        t0 = mem64[stack + frame.base_y]
                        t0 -= a3
                        a3 := t0

                        a4 := res
                        a0 = mem64[stack + frame.svc]
                        a1 = mem64[stack + frame.surf]
                        a5 = mem64[stack + frame.fg_argb]
                        invoke _blit_glyph_linear
                    end
                end
                prev_g := cur_g
                t0 = mem64[stack + frame.len]
            end

            // Return exact final pen X in 26.6 subpixels (end_x_q6)
            t0 = mem64[stack + frame.flags]
            t0 &= FLAG_MONO_GRID
            if t0 ~= 0 then
                res = mem64[stack + frame.cell_i]
                t1 = mem64[stack + frame.cell_w]
                res *= t1
                res <<= 6
                t1 = mem64[stack + frame.x0_q6]
                res += t1
            else
                t1 = mem64[stack + frame.s16]
                res := pen_fu
                res *= t1
                res >>>= 16
                t1 = mem64[stack + frame.x0_q6]
                res += t1
            end
        end
        ret
    end

// stats(arg0=service, arg1=out_stats)
stats:
    do
        let svc @ abi.arg0, out_s @ abi.arg1
        let t0 @ abi.t0

        if svc == 0 then
            ret
        end
        if out_s == 0 then
            ret
        end
        t0:32 = mem32[svc + Service.hits]
        mem32[out_s + Stats.hits] = t0:32
        t0:32 = mem32[svc + Service.misses]
        mem32[out_s + Stats.misses] = t0:32
        t0:32 = mem32[svc + Service.outline_rasts]
        mem32[out_s + Stats.outline_rasts] = t0:32
        t0:32 = mem32[svc + Service.msdf_rasts]
        mem32[out_s + Stats.msdf_rasts] = t0:32
        t0:32 = mem32[svc + Service.resets]
        mem32[out_s + Stats.resets] = t0:32
        t0:32 = mem32[svc + Service.arena_pos]
        mem32[out_s + Stats.arena_used] = t0:32
        ret
    end

end
