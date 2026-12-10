// user/tools/gimg/core/ipc_proto.asm — Confined GIMG Worker IPC Wire Protocol (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), little-endian, compile-time layout proofs.
//
// Handle Slot Convention for confined worker invocation:
//   Slot 0..2: Standard self handles (SelfProc, SelfVmSpace, SelfJob)
//   Slot 3:    HANDLE_GIMG_CTL — OBJ_CHANNEL_END carrying GimgRequest / GimgReply + VmObj handles
//
// Security & Resource Contract:
//   - Callers should seal untrusted input VmObjs read-only (VMO_SEAL_FLAG_READ_ONLY) before
//     transferring them, preventing concurrent mutation (TOCTOU) while the worker decodes images.
//   - Produced out_vmo handles (OP_TO_QOI / OP_TO_PNG) are trimmed to exact page-aligned size,
//     unmapped from worker RW space, permanently sealed VMO_F_SEALED_RO (NX), and transferred
//     with RIGHT_READ | RIGHT_MAP | RIGHT_INSPECT | RIGHT_DUP | RIGHT_TRANSFER (no WRITE/EXEC/CONTROL).

import "l0/ipc_types.asm" as ipc

// ---- Capability Slot & Protocol Constants ----
HANDLE_GIMG_CTL     = (1 << 16) | 3         // Slot 3 (gen=1): worker control ChannelEnd
GIMG_MAGIC          = 0x47494D47            // "GIMG" protocol magic

MAX_INPUT_BYTES     = 33554432              // 32 MiB per attached input VmObj

// ---- Request Opcodes (GimgRequest.op) ----
OP_INFO             = 1                     // RO in_vmo -> GimgReply(status, fmt, width, height, channels)
OP_TO_QOI           = 2                     // RO in_vmo -> permanently sealed RO NX QOI out_vmo
OP_TO_PNG           = 3                     // RO in_vmo -> permanently sealed RO NX PNG out_vmo

// ---- Frozen 24-Byte Request Payload (align 8) ----
struct GimgRequest, layout=c
    magic:      u32                         // +0x00  GIMG_MAGIC (0x47494D47)
    op:         u16                         // +0x04  OP_INFO / OP_TO_QOI / OP_TO_PNG
    reserved0:  u16                         // +0x06  must be 0
    flags:      u32                         // +0x08  reserved (must be 0)
    reserved1:  u32                         // +0x0C  must be 0
    in_len:     u64                         // +0x10  byte length of attached RO in_vmo
end

assert GimgRequest.SIZE == 24
assert GimgRequest.magic == 0
assert GimgRequest.op == 4
assert GimgRequest.reserved0 == 6
assert GimgRequest.flags == 8
assert GimgRequest.reserved1 == 12
assert GimgRequest.in_len == 16
assert GimgRequest.SIZE <= ipc.CHAN_MAX_MSG_BYTES

// ---- Frozen 32-Byte Reply Payload (align 8) ----
struct GimgReply, layout=c
    magic:      u32                         // +0x00  GIMG_MAGIC (0x47494D47)
    status:     u32                         // +0x04  0 (image_ops.OK) or image_ops.ERR_*
    fmt:        u32                         // +0x08  image_ops.FMT_* (detected input or output format)
    width:      u32                         // +0x0C  image width in pixels
    height:     u32                         // +0x10  image height in pixels
    channels:   u32                         // +0x14  channel count (1..4)
    out_len:    u64                         // +0x18  byte length of attached RO out_vmo (0 for OP_INFO / error)
end

assert GimgReply.SIZE == 32
assert GimgReply.magic == 0
assert GimgReply.status == 4
assert GimgReply.fmt == 8
assert GimgReply.width == 12
assert GimgReply.height == 16
assert GimgReply.channels == 20
assert GimgReply.out_len == 24
assert GimgReply.SIZE <= ipc.CHAN_MAX_MSG_BYTES
