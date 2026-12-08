// user/tests/m4_check.asm — Multi-Mode Ring-3/EL0 M4 & B3 Verification Worker (GEX_KIND_USER, PIC)
// Dispatched via initial entry_arg (arg0):
//   1 = Job A single-thread tight CPU loop (increments shared[0] until shared[16] != 0)
//   2 = Job B 8-thread tight CPU loop (spawns 7 siblings, all atomically increment shared[8] until shared[16] != 0)
//   3 = Cross-VA futex waker (maps shared VMO at non-default VA, writes sentinel, wakes shared[64])
//   4 = B3 bottom VM_GUARD_BOTH stack-guard faulter (dirties stack, then touches bottom guard page!)
//   5 = Unrelated sibling canary (spins briefly, exits cleanly with 0)
//   6 = Reserve-only FAULT_PAGE_UNCOMMITTED faulter
// Pre-wired handles (from overseer HandleGrant[]):
//   Slot 0 = self Proc, Slot 1 = self VmSpace, Slot 2 = owning Job, Slot 3 = shared VmObj, Slot 4 = Console Stream

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys

if_arch x86
    bits 64
end

export _start

SHARED_WORK_A   = 0
SHARED_WORK_B   = 8
SHARED_STOP     = 16
SHARED_READY    = 24
SHARED_SENTINEL = 32
SHARED_FUTEX    = 64

H_SELF_PROC     = (1 << 16) | 0
H_SELF_SPACE    = (1 << 16) | 1
H_SELF_JOB      = (1 << 16) | 2
H_SHARED_VMO    = (1 << 16) | 3
H_CON_STREAM    = (1 << 16) | 3
H_CTL_CHAN      = (1 << 16) | 4

region bss, write, nobits, align=16
    m5_desc:   reserve u8[ipc.ChanMsgDesc.SIZE]
    m5_msg:    reserve u8[64]
    m5_flood:  reserve u8[1024]
end

region text, exec, align=16
_start:
    do
        let mode @ abi.s0, shm @ abi.s1, i @ abi.s2, stk @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        mode = a0

        // Mode 11: M5 B4 Matrix 1 fast clean exit with exit_status = 42
        if mode == 11 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 42
            invoke usys.u_syscall5
        end

        // Mode 13: M6 B1 2-Window Compositor Client (Slot 3 = shared VmObj, Slot 4 = Compositor ChannelEnd)
        // Writes pixels to Slot 3 VmObj, sends 64B PresentReq (damage_ptr=0), waits for Feedback+BufferRelease!
        if mode == 13 then
            movi @a0, H_SELF_SPACE
            a1 = 0
            movi @a2, H_SHARED_VMO
            a3 = 0
            movi @a4, 4096
            a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
            invoke usys.u_sys_vm_map
            if r1 == err.OK then
                movi @t0, 0xff112233ff445566
                mem64[r0] = t0
            end

            // Build 64B PresentReq in m5_msg (damage_ptr = 0 per wire ABI!)
            addr @t0, m5_msg
            t1 = 0
            i = 0
            while i <u 64 do
                mem64[t0 + i] = t1
                i += 8
            end
            t1 = 1
            mem64[t0 + devt.PresentReq.backing_id] = t1
            t1 = 32
            mem32[t0 + devt.PresentReq.width] = t1:32
            mem32[t0 + devt.PresentReq.height] = t1:32
            t1 = 128
            mem32[t0 + devt.PresentReq.stride_bytes] = t1:32
            t1 = devt.FMT_XRGB8888
            mem16[t0 + devt.PresentReq.format] = t1
            t1 = 77
            mem64[t0 + devt.PresentReq.present_id] = t1

            addr @a2, m5_desc
            mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
            t1 = 0
            mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
            t1 = devt.PresentReq.SIZE
            mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
            t1 = 0
            mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
            mem32[a2 + ipc.ChanMsgDesc.flags] = t1:32
            mem32[a2 + ipc.ChanMsgDesc.pad] = t1:32
            a0 = sc.SYS_CHAN_SEND
            movi @a1, H_CTL_CHAN
            invoke usys.u_syscall5

            // Wait for 56B (32B PresentationFeedback + 24B BufferRelease) reply from compositor!
        .b1_wait_rep:
            addr @a2, m5_desc
            addr @t0, m5_msg
            mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
            t1 = 64
            mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
            t1 = 0
            mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
            a0 = sc.SYS_CHAN_RECV
            movi @a1, H_CTL_CHAN
            invoke usys.u_syscall5
            t1 = err.ERR_AGAIN
            if r1 == t1 then
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                goto .b1_wait_rep
            end
            // Verify released present_id == 77 -> exit 0!
            addr @t0, m5_msg
            t0 += 32
            t1 = mem64[t0 + devt.BufferRelease.present_id]
            if t1 == 77 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            a0 = sc.SYS_PROC_EXIT
            a1 = 9
            invoke usys.u_syscall5
        end

        // Mode 12: M6 B5 permanent-wedge DMA child (Slot 4 = Control ChannelEnd, Slot 5 = granted BLK Device!)
        // First verifies confinement (direct SYS_DEV_OPEN -> ERR_ACCESS), then pins 8 KiB DmaBuf on Slot 5, sets FI_WEDGE=2!
        if mode == 12 then
            a0 = sc.SYS_DEV_OPEN
            a1 = devt.DEV_KIND_BLK
            a2 = 0
            invoke usys.u_syscall5
            t1 = err.ERR_ACCESS
            if r1 ~= t1 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 99
                invoke usys.u_syscall5
            end
            movi @shm, ((1 << 16) | 5)                  // Slot 5 = granted BLK Device!

            a0 = sc.SYS_VMOBJ_CREATE
            movi @a1, H_SELF_JOB
            movi @a2, 8192
            a3 = 0
            invoke usys.u_syscall5
            i := r0                                     // vmo_h

            a0 = sc.SYS_DMABUF_CREATE
            a1 := i
            a2 = 0
            movi @a3, 8192
            a4 = devt.DMA_DIR_BIDIR
            a5 := shm
            invoke usys.u_syscall5

            // Confinement (K2): non-PID-1 child MUST be denied DEV_OP_FI_WEDGE (ERR_ACCESS)!
            a0 = sc.SYS_DEV_CONTROL
            a1 := shm
            a2 = devt.DEV_OP_FI_WEDGE
            a3 = 2
            a4 = 0
            invoke usys.u_syscall5
            t1 = err.ERR_ACCESS
            if r1 ~= t1 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 98
                invoke usys.u_syscall5
            end

            // Signal overseer "rdy" on Slot 4!
            addr @t0, m5_msg
            t1 = 'r'
            mem8[t0 + 0] = t1
            t1 = 'd'
            mem8[t0 + 1] = t1
            t1 = 'y'
            mem8[t0 + 2] = t1
            addr @a2, m5_desc
            mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
            t1 = 0
            mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
            t1 = 3
            mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
            t1 = 0
            mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
            mem32[a2 + ipc.ChanMsgDesc.flags] = t1:32
            mem32[a2 + ipc.ChanMsgDesc.pad] = t1:32
            a0 = sc.SYS_CHAN_SEND
            movi @a1, H_CTL_CHAN
            invoke usys.u_syscall5

        .b5_spin:
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            goto .b5_spin
        end

        // Mode 10: M5 Console supervised child (Slot 3 = ByteStream, Slot 4 = Control ChannelEnd)
        // Sends "ready", waits for CON_RESIZE (120x40), floods 8 KiB on ByteStream, waits for "stop", exits with code 7!
        if mode == 10 then
            // 1. Send "ready" (5 bytes) on Slot 4 control ChannelEnd
            addr @t0, m5_msg
            t1 = 'r'
            mem8[t0 + 0] = t1
            t1 = 'e'
            mem8[t0 + 1] = t1
            t1 = 'a'
            mem8[t0 + 2] = t1
            t1 = 'd'
            mem8[t0 + 3] = t1
            t1 = 'y'
            mem8[t0 + 4] = t1
            addr @a2, m5_desc
            mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
            t1 = 0
            mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
            t1 = 5
            mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
            t1 = 0
            mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
            mem32[a2 + ipc.ChanMsgDesc.flags] = t1:32
            mem32[a2 + ipc.ChanMsgDesc.pad] = t1:32
            a0 = sc.SYS_CHAN_SEND
            movi @a1, H_CTL_CHAN
            invoke usys.u_syscall5

            // 2. Receive CON_RESIZE (16 bytes) from overseer on Slot 4
        .wait_rsz:
            addr @a2, m5_desc
            addr @t0, m5_msg
            mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
            t1 = 0
            mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
            t1 = 64
            mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
            t1 = 0
            mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
            a0 = sc.SYS_CHAN_RECV
            movi @a1, H_CTL_CHAN
            invoke usys.u_syscall5
            t1 = err.ERR_AGAIN
            if r1 == t1 then
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                goto .wait_rsz
            end
            addr @t0, m5_msg
            t1:32 = mem32[t0 + ipc.ConsoleResizeMsg.kind]
            if t1:32 ~= ipc.CON_RESIZE then
                a0 = sc.SYS_PROC_EXIT
                a1 = 91
                invoke usys.u_syscall5
            end
            t1 = mem16[t0 + ipc.ConsoleResizeMsg.cols]
            if t1 ~= 120 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 92
                invoke usys.u_syscall5
            end

            // 3. Fill 1024 B pattern buffer and flood 8 KiB (8 x 1024 B) on ByteStream Slot 3!
            addr @t0, m5_flood
            i = 0
            while i <u 1024 do
                t1 = i
                t1 &= 0xff
                a3 = 0x5a
                t1 ^= a3
                mem8[t0 + i] = t1
                i += 1
            end
            shm = 0                                     // total bytes sent (target 8192)
            movi @t1, 8192
            while shm <u t1 do
                i = shm
                i &= 1023
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_CON_STREAM
                addr @a2, m5_flood
                a2 += i
                a3 = 1024
                a3 -= i
                invoke usys.u_syscall5
                if r1 == err.OK then
                    shm += r0
                else
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                end
                movi @t1, 8192
            end

            // 4. Wait for "stop" on Slot 4, then exit cleanly with code 7!
        .wait_stp:
            addr @a2, m5_desc
            addr @t0, m5_msg
            mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
            t1 = 0
            mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
            t1 = 64
            mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
            t1 = 0
            mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
            a0 = sc.SYS_CHAN_RECV
            movi @a1, H_CTL_CHAN
            invoke usys.u_syscall5
            t1 = err.ERR_AGAIN
            if r1 == t1 then
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                goto .wait_stp
            end
            a0 = sc.SYS_PROC_EXIT
            a1 = 7
            invoke usys.u_syscall5
        end

        // Mode 5: unrelated canary (proves unaffected Jobs continue progressing cleanly)
        if mode == 5 then
            i = 0
            movi @t1, 20000
            while i <u t1 do
                i += 1
            end
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

        // Mode 4: B3 stack-guard page faulter (touches bottom guard page below 16 KiB stack!)
        if mode == 4 then
            // Dirty usable stack pages cleanly, then touch [USER_STACK_TOP - 16384 - 16] (bottom guard!)
            movi @t0, 0x0000000020000000
            movi @t1, 16384
            t0 -= t1
            // Touch first usable byte (bottom of 16 KiB stack) -> succeeds!
            t1 = 0x55
            mem8[t0] = t1
            // Touch 16 bytes BELOW usable stack (inside 4 KiB unmapped VM_GUARD_LOW!) -> FAULT_GUARD_PAGE (3)!
            t0 -= 16
            t1 = mem64[t0]
            // Must never reach here!
            a0 = sc.SYS_PROC_EXIT
            a1 = 99
            invoke usys.u_syscall5
        end

        // Mode 6: Reserve-only FAULT_PAGE_UNCOMMITTED (9) faulter
        if mode == 6 then
            a0 = sc.SYS_VM_RESERVE
            movi @a1, H_SELF_SPACE
            a2 = 0
            a3 = typ.PAGE_SIZE
            a4 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                t0 = mem64[r0]                          // triggers FAULT_PAGE_UNCOMMITTED!
            end
            a0 = sc.SYS_PROC_EXIT
            a1 = 98
            invoke usys.u_syscall5
        end

        // Modes 1, 2, 3: map shared VmObj (Slot 3) at distinct VA (0x0000_0000_5500_0000)
        movi @a0, H_SELF_SPACE
        movi @a1, 0x0000000055000000
        movi @a2, H_SHARED_VMO
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = sc.SYS_PROC_EXIT
            a1 = 77
            invoke usys.u_syscall5
        end
        shm := r0

        // Mode 3: Cross-VA futex waker!
        if mode == 3 then
            // Wait until overseer signals it is entering futex_wait (or spin briefly)
            i = 0
            movi @t1, 200000
            while i <u t1 do
                i += 1
            end
            movi @t0, 0xcafebabe12345678
            mem64[shm + SHARED_SENTINEL] = t0
            t0 = 1
            mem32[shm + SHARED_FUTEX] = t0:32
            a0 = sc.SYS_FUTEX_WAKE
            a1 = shm
            a1 += SHARED_FUTEX
            a2 = 1
            invoke usys.u_syscall5
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

        // Mode 1: Job A single-thread tight non-yielding CPU spinner
        if mode == 1 then
            // Signal ready
            if_arch x86
                lock inc qword [@shm + SHARED_READY]
            elseif_arch aarch64
                add x9, @shm, SHARED_READY
            .a64_rdy_a:
                ldaxr x10, [x9]
                add x10, x10, 1
                stlxr w11, x10, [x9]
                cbnz w11, .a64_rdy_a
            end
        .spin_a:
            t0 = mem64[shm + SHARED_STOP]
            if t0 ~= 0 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            // Increment work_a in batches of 64 to reduce cache contention
            i = 0
            while i <u 64 do
                i += 1
            end
            if_arch x86
                lock add qword [@shm + SHARED_WORK_A], 64
            elseif_arch aarch64
                add x9, @shm, SHARED_WORK_A
            .a64_wrk_a:
                ldaxr x10, [x9]
                add x10, x10, 64
                stlxr w11, x10, [x9]
                cbnz w11, .a64_wrk_a
            end
            goto .spin_a
        end

        // Mode 2: Job B 8-thread tight non-yielding CPU spinner (1 main + 7 siblings!)
        if mode == 2 then
            // Allocate 8 * 4 KiB private stack VmObj for sibling threads
            a0 = sc.SYS_VMOBJ_CREATE
            movi @a1, H_SELF_JOB
            movi @a2, 32768
            a3 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                a2 := r0
                movi @a0, H_SELF_SPACE
                a1 = 0
                a3 = 0
                movi @a4, 32768
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 == err.OK then
                    stk := r0
                    i = 0
                    while i <u 7 do
                        a0 = sc.SYS_THREAD_CREATE
                        movi @a1, H_SELF_PROC
                        addr @a2, worker_b_thread
                        a3 = i
                        a3 += 1
                        a3 <<= 12                       // (i+1) * 4096
                        a3 += stk
                        a3 -= 16
                        a4 := shm
                        invoke usys.u_syscall5
                        i += 1
                    end
                end
            end

            // Main thread also spins on Job B!
            if_arch x86
                lock inc qword [@shm + SHARED_READY]
            elseif_arch aarch64
                add x9, @shm, SHARED_READY
            .a64_rdy_b:
                ldaxr x10, [x9]
                add x10, x10, 1
                stlxr w11, x10, [x9]
                cbnz w11, .a64_rdy_b
            end
        .spin_b_main:
            t0 = mem64[shm + SHARED_STOP]
            if t0 ~= 0 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
            i = 0
            while i <u 64 do
                i += 1
            end
            if_arch x86
                lock add qword [@shm + SHARED_WORK_B], 64
            elseif_arch aarch64
                add x9, @shm, SHARED_WORK_B
            .a64_wrk_bm:
                ldaxr x10, [x9]
                add x10, x10, 64
                stlxr w11, x10, [x9]
                cbnz w11, .a64_wrk_bm
            end
            goto .spin_b_main
        end

        a0 = sc.SYS_PROC_EXIT
        a1 = 1
        invoke usys.u_syscall5
    end

// Sibling worker thread for Mode 2 (Job B): arg0 = shm_va
align 4
worker_b_thread:
    do
        let shm @ abi.s0, i @ abi.s1, a0 @ abi.arg0, t0 @ abi.t0
        shm = a0
    .spin_b_sib:
        t0 = mem64[shm + SHARED_STOP]
        if t0 ~= 0 then
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end
        i = 0
        while i <u 64 do
            i += 1
        end
        if_arch x86
            lock add qword [@shm + SHARED_WORK_B], 64
        elseif_arch aarch64
            add x9, @shm, SHARED_WORK_B
        .a64_wrk_bs:
            ldaxr x10, [x9]
            add x10, x10, 64
            stlxr w11, x10, [x9]
            cbnz w11, .a64_wrk_bs
        end
        goto .spin_b_sib
    end

emit usys.text
end
