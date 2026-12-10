// user/tools/gimg/core/check_all.asm — Dual-Arch Contract & --no-simd Proof Gate for GIMG Core
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/qoi.asm" as qoi
import "user/lib/gfx/jpeg.asm" as jpeg
import "user/tools/gimg/core/image_ops.asm" as img
import "user/tools/gimg/core/ipc_proto.asm" as proto

org 0x100000
emit deflate.text
emit png.text
emit qoi.text
emit jpeg.text
emit img.text

align 8
emit deflate.rodata
emit png.rodata
