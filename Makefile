# Groudon bare-metal kernel build & verification Makefile
# Zero external linker or bootloader dependencies — 100% Kyogre (--emit gex / --emit bin)

KYOGRE      ?= $(HOME)/projects/kyogre/kyogre
PYTHON      ?= python3
QEMU_X64    ?= qemu-system-x86_64
QEMU_ARM64  ?= qemu-system-aarch64
BUILD_DIR   ?= build

KERNEL_X64   := $(BUILD_DIR)/groudon-x64.gex
KERNEL_ARM64 := $(BUILD_DIR)/groudon-arm64.gex
PVH_X64      := $(BUILD_DIR)/groudon-pvh.elf
IMG_ARM64    := $(BUILD_DIR)/Image

.PHONY: all kernel direct check lint wx test-m0 test-m0-neg test-m1 clean

all: kernel direct

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

# ---- Kernel Higher-Half W^X GEX1 Images (L0..L5 via src/spine.asm) ----
kernel: $(KERNEL_X64) $(KERNEL_ARM64)

$(KERNEL_X64): src/spine.asm $(wildcard src/l*/*.asm src/l*/*/*.asm) | $(BUILD_DIR)
	$(KYOGRE) build --emit gex --target sysv_x64 --prune \
		-g $(BUILD_DIR)/groudon-x64.defogger -m $(BUILD_DIR)/groudon-x64.map -d $(BUILD_DIR)/groudon-x64.d \
		-o $@ $<

$(KERNEL_ARM64): src/spine.asm $(wildcard src/l*/*.asm src/l*/*/*.asm) | $(BUILD_DIR)
	$(KYOGRE) build --emit gex --target aapcs64 --prune \
		-g $(BUILD_DIR)/groudon-arm64.defogger -m $(BUILD_DIR)/groudon-arm64.map -d $(BUILD_DIR)/groudon-arm64.d \
		-o $@ $<

# ---- Fast CI Direct-Boot Shims (embed exact kernel GEX1 via incbin, load via std/gex.asm) ----
direct: $(PVH_X64) $(IMG_ARM64)

$(PVH_X64): boot/direct/x86_64_pvh.asm boot/common/gex_load.asm boot/common/boot_pt.asm $(KERNEL_X64) | $(BUILD_DIR)
	$(KYOGRE) build --target sysv_x64 --emit bin -I $(BUILD_DIR) -D BOOT_INJECT_FAULT=0 \
		-o $@ -m $(BUILD_DIR)/groudon-pvh.map -d $(BUILD_DIR)/groudon-pvh.d $<

$(IMG_ARM64): boot/direct/aarch64_fdt.asm boot/common/gex_load.asm boot/common/boot_pt.asm $(KERNEL_ARM64) | $(BUILD_DIR)
	$(KYOGRE) build --target aapcs64 --emit bin -I $(BUILD_DIR) -D BOOT_INJECT_FAULT=0 \
		-o $@ -m $(BUILD_DIR)/Image.map -d $(BUILD_DIR)/Image.d $<

# ---- Static Gates (G0 contracts + --no-simd + [pin-clobber], G3 GEX1 W^X, G5 DAG/LOC/Stdlib) ----
lint:
	$(PYTHON) tools/ci/lint_repo.py

check: lint kernel
	$(PYTHON) tools/ci/check_g1_stack.py --kyogre $(KYOGRE) --spine src/spine.asm
	$(KYOGRE) check --no-simd --target sysv_x64,aapcs64 --contracts tools/ci/boot_common_check.asm
	$(MAKE) wx

wx: $(KERNEL_X64) $(KERNEL_ARM64)
	$(PYTHON) tools/ci/check_gex_wx.py --arch x86_64 $(KERNEL_X64)
	$(PYTHON) tools/ci/check_gex_wx.py --arch aarch64 $(KERNEL_ARM64)

# ---- Milestone M0 Direct-Boot Tests ----
test-m0: check direct
	$(PYTHON) tools/ci/check_arm64_image.py --image $(IMG_ARM64) --kernel-elf $(KERNEL_ARM64)
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --expect "[GROUDON] M0 OK arch=x86_64"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --expect "[GROUDON] M0 OK arch=aarch64"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 static checks, GEX1 W^X, --no-simd & Image verification PASSED (runtime skipped)"; \
	fi

test-m0-neg: kernel | $(BUILD_DIR)
	$(PYTHON) tools/ci/test_m0_negative.py --kyogre $(KYOGRE) --build-dir $(BUILD_DIR)

# ---- Milestone M1 Full Suite (PMM, W^X VMM, VM_GUARD_BOTH, Traps/ExFixup, Heap, Timers, G1/G3) ----
test-m1: check direct
	$(PYTHON) tools/ci/run_qemu.py --arch x86_64 --image $(PVH_X64) --append=--ktest=m1 --expect "[KTEST-RESULT] PASS passed=7 failed=0"
	@if command -v $(QEMU_ARM64) >/dev/null 2>&1; then \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --cpu max --append=--ktest=m1 --expect "[KTEST-RESULT] PASS passed=7 failed=0"; \
		$(PYTHON) tools/ci/run_qemu.py --arch aarch64 --image $(IMG_ARM64) --cpu cortex-a72 --append=--ktest=m1 --expect "[KTEST-RESULT] PASS passed=7 failed=0"; \
	else \
		echo "[WARN] $(QEMU_ARM64) not installed on host; aarch64 G0/G1/G3/G5 static & GEX1/Image proofs PASSED (runtime skipped)"; \
	fi

clean:
	rm -rf $(BUILD_DIR)

-include $(wildcard $(BUILD_DIR)/*.d)
