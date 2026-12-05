// tools/ci/boot_common_check.asm — Dual-target contract check harness for shared boot/common/*
import "boot/common/elf_load.asm" as el
import "boot/common/boot_pt.asm" as bpt

org 0x100000
emit el.text
emit bpt.text
