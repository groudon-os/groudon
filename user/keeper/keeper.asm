// user/keeper/keeper.asm — Groudon Bare-Metal PID 1 (keeper) & M4/B3 Userspace Verification Suite
// Spec: docs/spec/12-keeper-bare-metal-init.md, 09-bringup-milestones-and-verification.md §3
// Compiled with NO `org` -> emits GEX_KIND_USER + GEX_F_PIC strict W^X userspace image!
// Pre-wired boot handles:
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Root Job,
//   Slot 3 = Sealed m4_check.gex VmObj, Slot 4 = Console Stream

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/syspage.asm" as spg
import "l0/sys_types.asm" as st
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys

if_arch x86
    bits 64
end

export _start

H_SELF_PROC     = (1 << 16) | 0
H_SELF_SPACE    = (1 << 16) | 1
H_ROOT_JOB      = (1 << 16) | 2
H_CHECK_IMG     = (1 << 16) | 3
H_CONSOLE       = (1 << 16) | 4

SHARED_WORK_A   = 0
SHARED_WORK_B   = 8
SHARED_STOP     = 16
SHARED_READY    = 24
SHARED_SENTINEL = 32
SHARED_FUTEX    = 64

region rodata, alloc, align=8
msg_boot:       byte "[KEEPER] PID 1 online in Ring 3/EL0!\n", 0
msg_t1_ok:      byte "[KEEPER] PASS 1/6 syspage_seqlock_monotonic\n", 0
msg_t2_ok:      byte "[KEEPER] PASS 2/6 handles_and_syscall_matrix\n", 0
msg_t3_ok:      byte "[KEEPER] PASS 3/6 zero_overcommit_wx_and_quotas\n", 0
msg_t4_ok:      byte "[KEEPER] PASS 4/6 job_fair_smp_sched_8vs1\n", 0
msg_t5_ok:      byte "[KEEPER] PASS 5/6 cross_va_futex_timeout_and_unmap\n", 0
msg_t6_ok:      byte "[KEEPER] PASS 6/6 b3_guard_page_and_immutable_fault_record\n", 0
msg_all_ok:     byte "[KEEPER] ALL M4 + B3 USERSPACE CHECKS PASSED!\n", 0
msg_fail:       byte "[KEEPER] FAIL step=", 0
msg_nl:         byte "\n", 0
end

region bss, write, nobits, align=16
    quota_buf:  reserve u8[st.JobQuotaDesc.SIZE]
    desc_buf:   reserve u8[st.ProcSpawnDesc.SIZE]
    grants_buf: reserve u8[2 * st.HandleGrant.SIZE]
    frec1_buf:  reserve u8[64]
    frec2_buf:  reserve u8[64]
    digit_buf:  reserve u8[8]
    unmap_res:  reserve u64
    unmap_rdy:  reserve u64
    unmap_va:   reserve u64
    unmap_stk:  reserve u8[4096]
    fpu_bad:    reserve u64
    fpu_done:   reserve u64
    fpu_stk:    reserve u8[4096]
end

region text, exec, align=16
    // log_cstr(arg0=cstr) — write NUL-terminated string to pre-wired Console Stream (Slot 4)
    align 4
    log_cstr:
        do
            let s @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                s = a0
                n = 0
                while n <u 240 do
                    t0 = mem8[s + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_CONSOLE
                a2 := s
                a3 := n
                invoke usys.u_syscall5
            end
            ret
        end

    // fail_step(arg0=step_digit_char) -> noreturn (exits PID 1 with nonzero error code!)
    align 4
    fail_step:
        do
            let cval @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1
            cval = a0
            addr @a0, msg_fail
            invoke log_cstr
            addr @a0, digit_buf
            mem8[a0 + 0] = cval
            a1 = 0
            mem8[a0 + 1] = a1
            invoke log_cstr
            addr @a0, msg_nl
            invoke log_cstr
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
            invoke usys.u_syscall5
        end

    // wait_proc_done(arg0=proc_h, arg1=out_frec_va) -> ret0=OK or err
    align 4
    wait_proc_done:
        do
            let ph @ abi.s0, out @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, r1 @ abi.ret1, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                ph = a0
                out = a1
            .wp_loop:
                a0 = sc.SYS_PROC_FAULT_INFO
                a1 := ph
                a2 := out
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .wp_loop
                end
                r0 := r1
            end
            ret
        end

    // unmap_waiter_thread(arg0=futex_va) — parks in futex_wait until keeper vm_unmaps the VMA -> expects ERR_FAULT!
    align 4
    unmap_waiter_thread:
        do
            let fva @ abi.s0, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r1 @ abi.ret1, t0 @ abi.t0
            fva = a0
            addr @t0, unmap_rdy
            a0 = 1
            mem64[t0] = a0
            a0 = sc.SYS_FUTEX_WAIT
            a1 := fva
            a2 = 0
            a3 = 0
            invoke usys.u_syscall5
            addr @t0, unmap_res
            mem64[t0] = r1
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end

    // fpu_sentinel_thread() — loads distinct SIMD sentinel into xmm0/v0, yields/spins across preemption, checks preservation!
    align 4
    fpu_sentinel_thread:
        do
            let i @ abi.s0, a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            if_arch x86
                mov rax, 0x1122334455667788
                movq xmm0, rax
            elseif_arch aarch64
                movz x9, 0x7788
                movk x9, 0x5566, lsl 16
                movk x9, 0x3344, lsl 32
                movk x9, 0x1122, lsl 48
                fmov d0, x9
            end
            i = 0
            while i <u 20 do
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                i += 1
            end
            if_arch x86
                movq rax, xmm0
                mov rdx, 0x1122334455667788
                cmp rax, rdx
                je .fpu_s_ok
                lea r10, [rel fpu_bad]
                mov qword [r10], 1
            .fpu_s_ok:
            elseif_arch aarch64
                fmov x9, d0
                movz x10, 0x7788
                movk x10, 0x5566, lsl 16
                movk x10, 0x3344, lsl 32
                movk x10, 0x1122, lsl 48
                cmp x9, x10
                b.eq .fpu_s_ok
                adrp x10, fpu_bad
                add x10, x10, (fpu_bad & 0xfff)
                mov x9, 1
                str x9, [x10]
            .fpu_s_ok:
            end
            addr @t0, fpu_done
            t1 = 1
            mem64[t0] = t1
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end

_start:
    do
        let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        addr @a0, msg_boot
        invoke log_cstr

        // =====================================================================
        // TEST 1: GroudonSysPage RO Mapping + SeqLock Clock Monotonicity
        // =====================================================================
        movi @r_a, typ.SYSPAGE_VA
        t0 = mem64[r_a + spg.GroudonSysPage.magic]
        movi @t1, spg.SYSPAGE_MAGIC
        if t0 ~= t1 then
            a0 = '1'
            invoke fail_step
        end
        t0:32 = mem32[r_a + spg.GroudonSysPage.abi_version]
        if t0:32 ~= spg.SYSPAGE_ABI_VERSION then
            a0 = '1'
            invoke fail_step
        end
        t0:32 = mem32[r_a + spg.GroudonSysPage.page_size]
        movi @t1, typ.PAGE_SIZE
        if t0:32 ~= t1:32 then
            a0 = '1'
            invoke fail_step
        end
        invoke usys.u_clock_monotonic
        r_b := r0                                // prev_ns
        r_c = 0
        while r_c <u 2000 do
            invoke usys.u_clock_monotonic
            if r0 <u r_b then
                a0 = '1'
                invoke fail_step
            end
            r_b := r0
            r_c += 1
        end
        // Cross-check against SYS_CLOCK_MONOTONIC
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '1'
            invoke fail_step
        end
        addr @a0, msg_t1_ok
        invoke log_cstr

        // =====================================================================
        // TEST 2: Capability Handles, Attenuation, Generation Reuse & Syscall Matrix
        // =====================================================================
        // Unknown syscall 0x69 -> (0, ERR_UNSUPPORTED)
        a0 = 0x69
        invoke usys.u_syscall5
        t1 = err.ERR_UNSUPPORTED
        if r1 ~= t1 then
            a0 = '2'
            invoke fail_step
        end
        // Inspect Root Job handle -> kind == OBJ_JOB (1)
        a0 = sc.SYS_HANDLE_INSPECT
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '2'
            invoke fail_step
        end
        t0 = r0
        t0 &= 0xffff
        if t0 ~= typ.OBJ_JOB then
            a0 = '2'
            invoke fail_step
        end
        // Dup Root Job attenuated to RIGHT_INSPECT | RIGHT_DUP only
        a0 = sc.SYS_HANDLE_DUP
        movi @a1, H_ROOT_JOB
        a2 = typ.RIGHT_INSPECT | typ.RIGHT_DUP
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '2'
            invoke fail_step
        end
        r_a := r0                                // dup'd attenuated handle
        // Attempt rights escalation -> must fail with ERR_INVAL (per M5 error matrix)!
        a0 = sc.SYS_HANDLE_DUP
        a1 := r_a
        a2 = typ.RIGHT_INSPECT | typ.RIGHT_CONTROL
        invoke usys.u_syscall5
        t1 = err.ERR_INVAL
        if r1 ~= t1 then
            a0 = '2'
            invoke fail_step
        end
        // Close dup'd handle, then verify stale handle returns ERR_BAD_HANDLE (generation check!)
        a0 = sc.SYS_HANDLE_CLOSE
        a1 := r_a
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '2'
            invoke fail_step
        end
        a0 = sc.SYS_HANDLE_INSPECT
        a1 := r_a
        invoke usys.u_syscall5
        t1 = err.ERR_BAD_HANDLE
        if r1 ~= t1 then
            a0 = '2'
            invoke fail_step
        end
        addr @a0, msg_t2_ok
        invoke log_cstr

        // =====================================================================
        // TEST 3: Zero-Overcommit Admission, Job Quotas & Strict W^X Sealing
        // =====================================================================
        a0 = sc.SYS_JOB_CREATE
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        r_a := r0                                // quota_job_h

        // Cap quota_job_h at 16 KiB
        addr @t0, quota_buf
        movi @t1, 16384
        mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
        t1 = 100
        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
        t1 = 0
        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
        mem64[t0 + st.JobQuotaDesc.flags] = t1
        a0 = sc.SYS_JOB_SET_QUOTA
        a1 := r_a
        addr @a2, quota_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        // Request 32 KiB VmObj -> must fail with ERR_QUOTA!
        a0 = sc.SYS_VMOBJ_CREATE
        a1 := r_a
        movi @a2, 32768
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_QUOTA
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Request 4 KiB VmObj -> must succeed!
        a0 = sc.SYS_VMOBJ_CREATE
        a1 := r_a
        a2 = typ.PAGE_SIZE
        a3 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        r_b := r0                                // test_vmo_h

        // Attempt RWX map -> must fail with ERR_INVAL!
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE | mm.VM_PROT_EXEC
        invoke usys.u_sys_vm_map
        t1 = err.ERR_INVAL
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Attempt RX map BEFORE seal -> must fail with ERR_ACCESS!
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
        invoke usys.u_sys_vm_map
        t1 = err.ERR_ACCESS
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Map RW, verify seal while writable-mapped fails with ERR_BUSY!
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        r_c := r0                                // rw_va
        a0 = sc.SYS_VMOBJ_SEAL_EXEC
        a1 := r_b
        invoke usys.u_syscall5
        t1 = err.ERR_BUSY
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        // Unmap RW, seal exec, verify RW map now fails with ERR_ACCESS and RX map succeeds!
        a0 = sc.SYS_VM_UNMAP
        movi @a1, H_SELF_SPACE
        a2 := r_c
        a3 = typ.PAGE_SIZE
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        a0 = sc.SYS_VMOBJ_SEAL_EXEC
        a1 := r_b
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        t1 = err.ERR_ACCESS
        if r1 ~= t1 then
            a0 = '3'
            invoke fail_step
        end
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_b
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_EXEC
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = '3'
            invoke fail_step
        end
        addr @a0, msg_t3_ok
        invoke log_cstr

        // =====================================================================
        // TEST 4: Job-Fair Preemptive SMP Scheduling (Job A 1-thread vs Job B 8-threads on CPU 1!)
        // =====================================================================
        // Create shared 4 KiB VmObj and map in keeper at VA_1
        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, H_ROOT_JOB
        a2 = typ.PAGE_SIZE
        a3 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_a := r0                                // shared_vmo_h
        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := r_a
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_b := r0                                // shm_va

        // Create Job A & Job B pinned to CPU 1 (cpu_mask = 1<<1 = 2), equal cpu_weight = 100
        a0 = sc.SYS_JOB_CREATE
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        r_c := r0                                // job_a_h
        a0 = sc.SYS_JOB_CREATE
        movi @a1, H_ROOT_JOB
        invoke usys.u_syscall5
        r_d := r0                                // job_b_h

        addr @t0, quota_buf
        t1 = 0
        mem64[t0 + st.JobQuotaDesc.mem_limit] = t1
        t1 = 100
        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
        t1 = 0
        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
        t1 = 2                                  // pin to CPU 1!
        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
        t1 = 0
        mem64[t0 + st.JobQuotaDesc.flags] = t1

        a0 = sc.SYS_JOB_SET_QUOTA
        a1 := r_c
        addr @a2, quota_buf
        invoke usys.u_syscall5
        a0 = sc.SYS_JOB_SET_QUOTA
        a1 := r_d
        addr @a2, quota_buf
        invoke usys.u_syscall5

        // Build HandleGrant[0] = shared_vmo_h -> child Slot 3
        addr @t0, grants_buf
        mem64[t0 + st.HandleGrant.src_handle] = r_a
        t1 = 3
        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
        movi @t1, typ.RIGHT_ALL
        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
        t1 = 0
        mem32[t0 + st.HandleGrant.flags] = t1:32
        mem32[t0 + st.HandleGrant.pad] = t1:32

        // Spawn Job A (mode 1: 1 thread) & Job B (mode 2: 8 threads)
        addr @t0, desc_buf
        addr @t1, grants_buf
        mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
        t1 = 1
        mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
        t1 = 0
        mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
        t1 = 1                                  // entry_arg = 1 (Job A spinner)
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        movi @t1, 16384
        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

        a0 = sc.SYS_PROC_SPAWN
        a1 := r_c
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_e := r0                                // proc_a_h

        addr @t0, desc_buf
        t1 = 2                                  // entry_arg = 2 (Job B 8-thread spinner)
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        a1 := r_d
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '4'
            invoke fail_step
        end
        r_c := r0                                // reuse r_c = proc_b_h

        // Wait until both Jobs signal ready, then measure over 160 ms (~40 quanta!)
        t0 = mem64[r_b + SHARED_READY]
        while t0 <u 2 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            t0 = mem64[r_b + SHARED_READY]
        end
        // Reset counters after warmup
        t0 = 0
        mem64[r_b + SHARED_WORK_A] = t0
        mem64[r_b + SHARED_WORK_B] = t0

        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        r_d := r0
        movi @t0, 160000000                     // 160 ms measurement window
        r_d += t0
    .wait_fair:
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        if r0 <u r_d then
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            goto .wait_fair
        end

        // Stop both Jobs and verify neither starved (work_a > 0, work_b > 0, ratio within 2x — Job-fair 8v1!)
        t0 = 1
        mem64[r_b + SHARED_STOP] = t0

        a0 := r_e
        addr @a1, frec1_buf
        invoke wait_proc_done
        a0 := r_c
        addr @a1, frec2_buf
        invoke wait_proc_done

        t0 = mem64[r_b + SHARED_WORK_A]
        t1 = mem64[r_b + SHARED_WORK_B]
        if t0 == 0 then
            a0 = '4'
            invoke fail_step
        end
        if t1 == 0 then
            a0 = '4'
            invoke fail_step
        end
        // Verify 1-thread Job A got at least 30% of total work (without Job-fair, 8v1 would give <= 11%!)
        a0 = t0
        a0 += t1                                // total
        a1 = t0
        t1 = 100
        a1 *= t1
        if_arch x86
            mov rax, @a1
            xor edx, edx
            div @a0
            mov @a1, rax
        elseif_arch aarch64
            udiv @a1, @a1, @a0
        end
        if a1 <u 30 then
            a0 = '4'
            invoke fail_step
        end
        if a1 >u 70 then
            a0 = '4'
            invoke fail_step
        end
        addr @a0, msg_t4_ok
        invoke log_cstr

        // =====================================================================
        // TEST 5: Cross-VA (VmObj, offset) Futex + Error Matrix + Timeout
        // =====================================================================
        // Unaligned futex VA -> ERR_INVAL
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += 1
        a2 = 0
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_INVAL
        if r1 ~= t1 then
            a0 = 'a'
            invoke fail_step
        end
        // Unmapped futex VA -> ERR_FAULT
        a0 = sc.SYS_FUTEX_WAIT
        movi @a1, 0x0000000012340000
        a2 = 0
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_FAULT
        if r1 ~= t1 then
            a0 = 'b'
            invoke fail_step
        end
        // Mismatched expected value -> ERR_AGAIN
        t0 = 42
        mem32[r_b + SHARED_FUTEX] = t0:32
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += SHARED_FUTEX
        a2 = 99
        a3 = 0
        invoke usys.u_syscall5
        t1 = err.ERR_AGAIN
        if r1 ~= t1 then
            a0 = 'c'
            invoke fail_step
        end
        // Short deadline timeout (10 ms) -> ERR_TIMED_OUT!
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        a3 = r0
        movi @t0, 10000000                      // +10 ms
        a3 += t0
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += SHARED_FUTEX
        a2 = 42
        invoke usys.u_syscall5
        t1 = err.ERR_TIMED_OUT
        if r1 ~= t1 then
            a0 = 'd'
            invoke fail_step
        end

        // Cross-VA wake: reset futex word to 0, spawn m4_check (mode 3) mapping SAME VmObj at 0x55000000!
        t0 = 0
        mem32[r_b + SHARED_FUTEX] = t0:32
        mem64[r_b + SHARED_SENTINEL] = t0
        addr @t0, desc_buf
        t1 = 3                                  // entry_arg = 3 (cross-VA futex waker)
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'e'
            invoke fail_step
        end
        r_c := r0

        // Wait on VA_1 + SHARED_FUTEX (with 1 s safety deadline)
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        a3 = r0
        movi @t0, 1000000000
        a3 += t0
        a0 = sc.SYS_FUTEX_WAIT
        a1 = r_b
        a1 += SHARED_FUTEX
        a2 = 0
        invoke usys.u_syscall5
        // Either woken cleanly (OK) or waker already flipped 0->1 before park (ERR_AGAIN) — either way sentinel MUST match!
        if r1 ~= err.OK then
            t1 = err.ERR_AGAIN
            if r1 ~= t1 then
                a0 = 'f'
                invoke fail_step
            end
        end
        t0 = mem64[r_b + SHARED_SENTINEL]
        movi @t1, 0xcafebabe12345678
        if t0 ~= t1 then
            a0 = 'g'
            invoke fail_step
        end
        a0 := r_c
        addr @a1, frec1_buf
        invoke wait_proc_done

        // Test 5b: vm_unmap cancels parked futex waiter with ERR_FAULT!
        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, H_ROOT_JOB
        a2 = typ.PAGE_SIZE
        a3 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'h'
            invoke fail_step
        end
        a2 := r0
        movi @a0, H_SELF_SPACE
        a1 = 0
        a3 = 0
        a4 = typ.PAGE_SIZE
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        if r1 ~= err.OK then
            a0 = 'i'
            invoke fail_step
        end
        r_c := r0                               // temp_futex_va
        addr @t0, unmap_res
        t1 = 0
        mem64[t0] = t1
        addr @t0, unmap_rdy
        mem64[t0] = t1

        a0 = sc.SYS_THREAD_CREATE
        movi @a1, H_SELF_PROC
        addr @a2, unmap_waiter_thread
        addr @a3, unmap_stk
        movi @t0, 4080
        a3 += t0
        a4 := r_c
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'j'
            invoke fail_step
        end
        // Wait for waiter thread to enter kernel futex_wait, then unmap the VMA!
        addr @t0, unmap_rdy
        t1 = mem64[t0]
        while t1 == 0 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            addr @t0, unmap_rdy
            t1 = mem64[t0]
        end
        // Yield several times so waiter parks inside futex_wait
        r_d = 0
        while r_d <u 8 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            r_d += 1
        end
        a0 = sc.SYS_VM_UNMAP
        movi @a1, H_SELF_SPACE
        a2 := r_c
        a3 = typ.PAGE_SIZE
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'k'
            invoke fail_step
        end
        // Wait for waiter to record ERR_FAULT
        addr @t0, unmap_res
        t1 = mem64[t0]
        while t1 == 0 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            addr @t0, unmap_res
            t1 = mem64[t0]
        end
        t0 = err.ERR_FAULT
        if t1 ~= t0 then
            a0 = 'l'
            invoke fail_step
        end

        // Test 5c: Eager FPU/SIMD context preservation across threads (two distinct XMM0/D0 sentinels!)
        addr @t0, fpu_bad
        t1 = 0
        mem64[t0] = t1
        addr @t0, fpu_done
        mem64[t0] = t1
        a0 = sc.SYS_THREAD_CREATE
        movi @a1, H_SELF_PROC
        addr @a2, fpu_sentinel_thread
        addr @a3, fpu_stk
        movi @t0, 4080
        a3 += t0
        a4 = 0
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = 'm'
            invoke fail_step
        end
        if_arch x86
            mov rax, 0xaabbccddeeff0011
            movq xmm0, rax
        elseif_arch aarch64
            movz x9, 0x0011
            movk x9, 0xeeff, lsl 16
            movk x9, 0xccdd, lsl 32
            movk x9, 0xaabb, lsl 48
            fmov d0, x9
        end
        addr @t0, fpu_done
        t1 = mem64[t0]
        while t1 == 0 do
            a0 = sc.SYS_THREAD_YIELD
            invoke usys.u_syscall5
            addr @t0, fpu_done
            t1 = mem64[t0]
        end
        if_arch x86
            movq rax, xmm0
            mov rdx, 0xaabbccddeeff0011
            cmp rax, rdx
            je .fpu_m_ok
            lea r10, [rel fpu_bad]
            mov qword [r10], 1
        .fpu_m_ok:
        elseif_arch aarch64
            fmov x9, d0
            movz x10, 0x0011
            movk x10, 0xeeff, lsl 16
            movk x10, 0xccdd, lsl 32
            movk x10, 0xaabb, lsl 48
            cmp x9, x10
            b.eq .fpu_m_ok
            adrp x10, fpu_bad
            add x10, x10, (fpu_bad & 0xfff)
            mov x9, 1
            str x9, [x10]
        .fpu_m_ok:
        end
        addr @t0, fpu_bad
        t1 = mem64[t0]
        if t1 ~= 0 then
            a0 = 'n'
            invoke fail_step
        end

        addr @a0, msg_t5_ok
        invoke log_cstr

        // =====================================================================
        // TEST 6: B3 Guard-Page Fault, Immutable Non-Destructive FaultRecord & Sibling Isolation
        // =====================================================================
        // Spawn unrelated sibling canary (mode 5) alongside B3 guard-page faulter (mode 4)!
        addr @t0, desc_buf
        t1 = 0
        mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
        t1 = 5
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        r_c := r0                                // canary_h

        // Spawn B3 bottom stack-guard faulter (mode 4, stack_bytes = 16384 -> guard at 0x1fffb000..0x1fffc000!)
        addr @t0, desc_buf
        t1 = 4
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        movi @t1, 16384
        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        r_d := r0                                // faulter_h

        // Read FaultRecord TWICE and verify byte-identical immutability + FAULT_GUARD_PAGE (3)!
        a0 := r_d
        addr @a1, frec1_buf
        invoke wait_proc_done
        if r0 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        a0 = sc.SYS_PROC_FAULT_INFO
        a1 := r_d
        addr @a2, frec2_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end

        addr @a0, frec1_buf
        t0:32 = mem32[a0 + tt.FaultRecord.reason]
        if t0:32 ~= tt.FAULT_GUARD_PAGE then
            a0 = '6'
            invoke fail_step
        end
        // Verify exact fault_addr == 0x20000000 - 16384 - 16 = 0x1fffbff0
        t0 = mem64[a0 + tt.FaultRecord.fault_addr]
        movi @t1, 0x000000001fffbff0
        if t0 ~= t1 then
            a0 = '6'
            invoke fail_step
        end
        // Byte-for-byte identity across both reads (non-destructive!)
        addr @a1, frec2_buf
        r_e = 0
        while r_e <u 64 do
            t0 = mem64[a0 + r_e]
            t1 = mem64[a1 + r_e]
            if t0 ~= t1 then
                a0 = '6'
                invoke fail_step
            end
            r_e += 8
        end

        // Verify sibling canary exited cleanly with FAULT_NONE (0)!
        a0 := r_c
        addr @a1, frec1_buf
        invoke wait_proc_done
        if r0 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        addr @a0, frec1_buf
        t0:32 = mem32[a0 + tt.FaultRecord.reason]
        if t0:32 ~= tt.FAULT_NONE then
            a0 = '6'
            invoke fail_step
        end

        // Verify reserve-only fault classifies as FAULT_PAGE_UNCOMMITTED (9)!
        addr @t0, desc_buf
        t1 = 6
        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
        a0 = sc.SYS_PROC_SPAWN
        movi @a1, H_ROOT_JOB
        movi @a2, H_CHECK_IMG
        addr @a3, desc_buf
        invoke usys.u_syscall5
        if r1 ~= err.OK then
            a0 = '6'
            invoke fail_step
        end
        a0 := r0
        addr @a1, frec1_buf
        invoke wait_proc_done
        addr @a0, frec1_buf
        t0:32 = mem32[a0 + tt.FaultRecord.reason]
        if t0:32 ~= tt.FAULT_PAGE_UNCOMMITTED then
            a0 = '6'
            invoke fail_step
        end

        addr @a0, msg_t6_ok
        invoke log_cstr
        addr @a0, msg_all_ok
        invoke log_cstr

        // Clean PID 1 exit with code 0 -> signals ktest_m4 PASS!
        a0 = sc.SYS_PROC_EXIT
        a1 = 0
        invoke usys.u_syscall5
    end

emit usys.text
end
