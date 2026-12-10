// user/tools/gcheck/core/check_all.asm — Dual-Arch Contract & --no-simd Proof Gate for gcheck Core Library
import "std/hash/crc32c.asm" as crc32c
import "user/tools/gcheck/core/check_bins.asm" as bins
import "user/tools/gcheck/core/lint_and_g1.asm" as lg1

org 0x100000

emit crc32c.text
emit bins.text
emit lg1.text

align 8
emit crc32c.rodata
emit bins.rodata
emit lg1.rodata
