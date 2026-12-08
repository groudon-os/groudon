// user/lib/gfx/vector.asm — Authoritative GVEC v1 Vector Graphics Engine & GVP2 Icon Pack Reader
// Dependencies: std/gfx/blit.asm, std/gfx/png.asm, std/compress/deflate.asm, std/enc/codec.asm,
//               user/lib/gfx/math.asm, user/lib/gfx/color.asm, user/lib/gfx/blur_shadow.asm,
//               user/lib/gfx/vector_rast.asm, user/lib/gfx/vector_parse.asm
// Pure dual-arch (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`), 0 bytes emitted on import.
// Conforms to docs/spec/13-gvec-vector-format.md.
// Regions: rodata, text

import "user/lib/gfx/vector_rast.asm" as rast
import "user/lib/gfx/vector_parse.asm" as parse

if_arch x86
    bits 64
end

// ============================================================================
// Public Constants & Error Codes
// ============================================================================

ERR_OK             = rast.ERR_OK
ERR_SYNTAX         = rast.ERR_SYNTAX
ERR_UNSUPPORTED    = rast.ERR_UNSUPPORTED
ERR_RANGE          = rast.ERR_RANGE
ERR_LIMIT          = rast.ERR_LIMIT
ERR_UNBALANCED     = rast.ERR_UNBALANCED
ERR_INVALID_REF    = rast.ERR_INVALID_REF
ERR_NOT_FOUND      = rast.ERR_NOT_FOUND
ERR_OUT_OF_MEMORY  = rast.ERR_OUT_OF_MEMORY
ERR_BAD_ARG        = rast.ERR_BAD_ARG

RENDER_STRETCH     = rast.RENDER_STRETCH
RENDER_DEFLATE     = rast.RENDER_DEFLATE

PACK_KIND_RAW      = rast.PACK_KIND_RAW
PACK_KIND_DEFLATE  = rast.PACK_KIND_DEFLATE
PACK_FLAG_SYMBOLIC = rast.PACK_FLAG_SYMBOLIC
PACK_FLAG_COLOR    = rast.PACK_FLAG_COLOR

// ============================================================================
// Public Structs (layout=c, compile-time verified against vector_rast.asm)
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
assert PackEntry.SIZE         == rast.PackEntry.SIZE
assert PackEntry.payload_ptr  == rast.PackEntry.payload_ptr
assert PackEntry.payload_len  == rast.PackEntry.payload_len
assert PackEntry.raw_len      == rast.PackEntry.raw_len
assert PackEntry.kind         == rast.PackEntry.kind
assert PackEntry.flags        == rast.PackEntry.flags
assert PackEntry.nominal_size == rast.PackEntry.nominal_size

struct Diagnostic, layout=c
    error_code: u32         // +0
    line:       u32         // +4
    column:     u32         // +8
    _pad:       u32         // +12
end
assert Diagnostic.SIZE       == rast.Diagnostic.SIZE
assert Diagnostic.error_code == rast.Diagnostic.error_code
assert Diagnostic.line       == rast.Diagnostic.line
assert Diagnostic.column     == rast.Diagnostic.column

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
assert RenderSpec.SIZE        == rast.RenderSpec.SIZE
assert RenderSpec.src_ptr     == rast.RenderSpec.src_ptr
assert RenderSpec.src_len     == rast.RenderSpec.src_len
assert RenderSpec.scratch_ptr == rast.RenderSpec.scratch_ptr
assert RenderSpec.scratch_len == rast.RenderSpec.scratch_len
assert RenderSpec.dst_x       == rast.RenderSpec.dst_x
assert RenderSpec.dst_y       == rast.RenderSpec.dst_y
assert RenderSpec.dst_width   == rast.RenderSpec.dst_width
assert RenderSpec.dst_height  == rast.RenderSpec.dst_height
assert RenderSpec.tint_argb   == rast.RenderSpec.tint_argb
assert RenderSpec.flags       == rast.RenderSpec.flags
assert RenderSpec.out_diag    == rast.RenderSpec.out_diag

// ============================================================================
// Public Routine Contracts
// ============================================================================

// pack_find(pack_ptr: *const u8, pack_len: u64, name_ptr: *const u8, name_len: u64, out_entry: *PackEntry) -> err: u64
contract pack_find
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

// validate(src_ptr: *const u8, src_len: u64, out_diag: *Diagnostic) -> err: u64
contract validate
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 15360
    stack_net 0
end

// render(surface: *blit.BlitSurface, spec: *RenderSpec) -> err: u64
contract render
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 6144
    stack_net 0
end

// ============================================================================
// Regions (zero bytes emitted on import)
// ============================================================================

region rodata, align=8
emit rast.rodata
emit parse.rodata
end

region text, align=16
emit rast.text
emit parse.text

pack_find:
    do
        tail_invoke parse.pack_find_impl
    end

validate:
    do
        tail_invoke parse.validate_doc
    end

render:
    do
        tail_invoke parse.render_doc
    end

end
