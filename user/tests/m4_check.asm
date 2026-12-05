// user/tests/m4_check.asm — Multi-Mode Ring-3/EL0 M4 & B3 Verification Worker (GEX_KIND_USER, PIC)
// Dispatched via initial entry_arg (arg0):
//   1 = Job A single-thread tight CPU loop (increments shared[0] until shared[16] != 0)
//   2 = Job B 8-thread tight CPU loop (spawns 7 siblings, all atomically increment shared[8] until shared[16] != 0)
//   3 = Cross-VA futex waker (maps shared VMO at non-default VA, writes sentinel, wakes shared[64])
//   4 = B3 bottom VM_GUARD_BOTH stack-guard faulter (dirties stack, then touches bottom guard page!)
//   5 = Unrelated sibling canary (spins briefly, exits cleanly with 0)
//   6 = Reserve-only FAULT_PAGE_UNCOMMITTED faulter
// Pre-wired handles (from keeper HandleGrant[]):
//   Slot 0 = self Proc, Slot 1 = self VmSpace, Slot 2 = owning Job, Slot 3 = shared VmObj, Slot 4 = Console Stream

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys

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

region text, exec, align=16
_start:
    do
        let mode @ abi.s0, shm @ abi.s1, i @ abi.s2, stk @ abi.s3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        mode = a0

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
            // Wait until keeper signals it is entering futex_wait (or spin briefly)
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
                mov x10, 1
                ldaddal x10, xzr, [x9]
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
                mov x10, 64
                ldaddal x10, xzr, [x9]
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
                mov x10, 1
                ldaddal x10, xzr, [x9]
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
                mov x10, 64
                ldaddal x10, xzr, [x9]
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
            mov x10, 64
            ldaddal x10, xzr, [x9]
        end
        goto .spin_b_sib
    end

emit usys.text
end
