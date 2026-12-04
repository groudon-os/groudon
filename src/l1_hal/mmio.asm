// src/l1_hal/mmio.asm — L1 HAL: width-exact MMIO accessors (never use std/mem on Device MMIO)
// Spec: docs/spec/08-kyogre-toolchain-and-gaps.md §4

if_arch x86
    bits 64
end

region text
    align 4
    contract mmio_read8
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read8:
        do
            let va @ abi.arg0, res @ abi.ret0
            res = mem8[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_read16
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read16:
        do
            let va @ abi.arg0, res @ abi.ret0
            res = mem16[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_read32
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read32:
        do
            let va @ abi.arg0, res @ abi.ret0
            res:32 = mem32[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_read64
        inputs    abi.arg0
        outputs   abi.ret0
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_read64:
        do
            let va @ abi.arg0, res @ abi.ret0
            res = mem64[va]
            if_arch aarch64
                dmb oshld
            elseif_arch x86
            end
            ret
        end

    align 4
    contract mmio_write8
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write8:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem8[va] = val
            ret
        end

    align 4
    contract mmio_write16
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write16:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem16[va] = val
            ret
        end

    align 4
    contract mmio_write32
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write32:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem32[va] = val:32
            ret
        end

    align 4
    contract mmio_write64
        inputs    abi.arg0, abi.arg1
        outputs   none
        clobbers  none
        stack_max 0
        stack_net 0
    end
    mmio_write64:
        do
            let va @ abi.arg0, val @ abi.arg1
            if_arch aarch64
                dmb oshst
            elseif_arch x86
            end
            mem64[va] = val
            ret
        end
end
