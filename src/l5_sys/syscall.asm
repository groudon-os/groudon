// src/l5_sys/syscall.asm — L5 SYS: Unified Dual-Arch Syscall Dispatch & Verified TrapCallbacks Table
// Spec: docs/spec/05-syscall-abi-ports-and-ipc.md §1–§3

import "l0/errors.asm" as err
import "l0/syscalls.asm" as sc
import "l0/trap_types.asm" as tt
import "l0/lock_types.asm" as lt
import "l0/dev_types.asm" as devt
import "l1/traps.asm" as traps
import "l1/timer.asm" as timer
import "l3/core.asm" as core
import "l4/devices.asm" as dev

if_arch x86
    bits 64
end

region rodata
    align 8
trap_callbacks_tbl:
    qword syscall_dispatch          // advise:callback lt.cb_syscall_fn
    qword core.core_handle_user_fault // advise:callback lt.cb_user_fault_fn
    qword core.core_sched_resched   // advise:callback lt.cb_sched_tick_fn
    qword core.core_sched_resched   // advise:callback lt.cb_sched_tick_fn
dev_callbacks_tbl:
    qword dev.dev_on_proc_teardown  // advise:callback lt.cb_dev_teardown_fn
    qword dev.dev_poll_all          // advise:callback lt.cb_dev_poll_fn
end

region text
    // syscall_install_callbacks() — register verified TrapCallbacks & DevCallbacks tables
    align 4
    contract syscall_install_callbacks
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.t0, flags
        stack_max 16
        stack_net 0
    end
    syscall_install_callbacks:
        do
            let a0 @ abi.arg0
            frame save abi.lr, align 16
                addr @a0, trap_callbacks_tbl
                invoke traps.traps_set_callbacks
                addr @a0, dev_callbacks_tbl
                invoke core.core_set_dev_callbacks
            end
            ret
        end

    // syscall_dispatch(arg0=sys_num, arg1=tf_ptr, cpu) -> (ret0=val, ret1=err)
    // Matches lt.cb_syscall_fn contract cleanly! Extracts wire args (rdi,rsi,rdx,r10,r8,r9 / x0..x5) from tf_ptr.
    align 4
if_arch aarch64
    contract syscall_dispatch
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15, v16, v17, v18, v19, v20, v21, v22, v23, v24, v25, v26, v27, v28, v29, v30, v31, flags
        stack_max 1536
        stack_net 0
    end
elseif_arch x86
    contract syscall_dispatch
        inputs    abi.arg0, abi.arg1, cpu
        outputs   abi.ret0, abi.ret1
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 1536
        stack_net 0
    end
end
    syscall_dispatch:
        do
            let in_num @ abi.arg0, in_tf @ abi.arg1
            let num @ abi.s0, tf @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1

            frame save abi.lr, abi.s0, abi.s1, align 16
                num = in_num
                tf = in_tf

                // Extract 6 syscall wire arguments from architecture TrapFrame
                if_arch x86
                    mov @a0, qword [@tf + tt.TrapFrameX64.rdi]
                    mov @a1, qword [@tf + tt.TrapFrameX64.rsi]
                    mov @a2, qword [@tf + tt.TrapFrameX64.rdx]
                    mov @a3, qword [@tf + tt.TrapFrameX64.r10]
                    mov @a4, qword [@tf + tt.TrapFrameX64.r8]
                    mov @a5, qword [@tf + tt.TrapFrameX64.r9]
                elseif_arch aarch64
                    ldr @a0, [@tf, 0]
                    ldr @a1, [@tf, 8]
                    ldr @a2, [@tf, 16]
                    ldr @a3, [@tf, 24]
                    ldr @a4, [@tf, 32]
                    ldr @a5, [@tf, 40]
                end

                // Handles & Clock (0x00..0x0F)
                if num == sc.SYS_HANDLE_CLOSE then
                    invoke core.core_sys_handle_close
                elseif num == sc.SYS_HANDLE_DUP then
                    invoke core.core_sys_handle_dup
                elseif num == sc.SYS_HANDLE_INSPECT then
                    invoke core.core_sys_handle_inspect
                elseif num == sc.SYS_CLOCK_MONOTONIC then
                    invoke timer.timer_now_ns
                    r1 = err.OK

                // Jobs, Procs & Threads (0x10..0x1F)
                elseif num == sc.SYS_JOB_CREATE then
                    invoke core.core_sys_job_create
                elseif num == sc.SYS_JOB_SET_QUOTA then
                    invoke core.core_sys_job_set_quota
                elseif num == sc.SYS_JOB_KILL then
                    invoke core.core_sys_job_kill
                elseif num == sc.SYS_PROC_SPAWN then
                    invoke core.core_sys_proc_spawn
                elseif num == sc.SYS_PROC_EXIT then
                    invoke core.core_sys_proc_exit
                elseif num == sc.SYS_PROC_KILL then
                    invoke core.core_sys_proc_kill
                elseif num == sc.SYS_PROC_FAULT_INFO then
                    invoke core.core_sys_proc_fault_info
                elseif num == sc.SYS_THREAD_CREATE then
                    invoke core.core_sys_thread_create
                elseif num == sc.SYS_THREAD_EXIT then
                    invoke core.core_sys_thread_exit
                elseif num == sc.SYS_THREAD_YIELD then
                    invoke dev.dev_poll_all
                    invoke core.core_sched_resched
                    r0 = 0
                    r1 = err.OK
                elseif num == sc.SYS_FUTEX_WAIT then
                    invoke core.core_sys_futex_wait
                elseif num == sc.SYS_FUTEX_WAKE then
                    invoke core.core_sys_futex_wake
                elseif num == sc.SYS_PROC_START then
                    invoke core.core_sys_proc_start
                elseif num == sc.SYS_PROC_GET_VMSPACE then
                    invoke core.core_sys_proc_get_vmspace

                // Memory & DMA (0x20..0x27)
                elseif num == sc.SYS_VMOBJ_CREATE then
                    invoke core.core_sys_vmo_create
                elseif num == sc.SYS_VMOBJ_SEAL_EXEC then
                    invoke core.core_sys_vmo_seal_exec
                elseif num == sc.SYS_VM_RESERVE then
                    invoke core.core_sys_vm_reserve
                elseif num == sc.SYS_VM_COMMIT then
                    invoke core.core_sys_vm_commit
                elseif num == sc.SYS_VM_MAP then
                    invoke core.core_sys_vm_map
                elseif num == sc.SYS_VM_UNMAP then
                    invoke core.core_sys_vm_unmap
                elseif num == sc.SYS_DMABUF_CREATE then
                    invoke dev.dev_sys_dmabuf_create
                elseif num == sc.SYS_DMABUF_SYNC then
                    invoke dev.dev_sys_dmabuf_sync

                // Ports & Async I/O (0x30..0x35)
                elseif num == sc.SYS_PORT_CREATE then
                    invoke core.core_sys_port_create
                elseif num == sc.SYS_PORT_BIND then
                    invoke core.core_sys_port_bind
                elseif num == sc.SYS_PORT_TIMER then
                    invoke core.core_sys_port_timer
                elseif num == sc.SYS_PORT_SUBMIT_BATCH then
                    invoke dev.dev_sys_port_submit_batch
                elseif num == sc.SYS_PORT_CANCEL then
                    invoke core.core_sys_port_cancel
                elseif num == sc.SYS_PORT_WAIT then
                    invoke core.core_sys_port_wait

                // IPC: ChannelEnd & ByteStream (0x40..0x46)
                elseif num == sc.SYS_CHAN_CREATE then
                    invoke core.core_sys_chan_create
                elseif num == sc.SYS_CHAN_SEND then
                    invoke core.core_sys_chan_send
                elseif num == sc.SYS_CHAN_RECV then
                    invoke core.core_sys_chan_recv
                elseif num == sc.SYS_STREAM_CREATE then
                    invoke core.core_sys_stream_create
                elseif num == sc.SYS_STREAM_WRITE then
                    invoke core.core_sys_stream_write
                elseif num == sc.SYS_STREAM_READ then
                    invoke core.core_sys_stream_read
                elseif num == sc.SYS_STREAM_HALF_CLOSE then
                    invoke core.core_sys_stream_half_close

                // Storage & GFS (0x50..0x58)
                elseif num == sc.SYS_DIR_OPEN then
                    invoke dev.dev_sys_dir_open
                elseif num == sc.SYS_DIR_LIST then
                    invoke dev.dev_sys_dir_list
                elseif num == sc.SYS_FILE_OPEN then
                    invoke dev.dev_sys_file_open
                elseif num == sc.SYS_FILE_STAT then
                    invoke dev.dev_sys_file_stat
                elseif num == sc.SYS_FS_TX_BEGIN then
                    invoke dev.dev_sys_fs_tx_begin
                elseif num == sc.SYS_FS_TX_STAGE then
                    invoke dev.dev_sys_fs_tx_stage
                elseif num == sc.SYS_FS_TX_COMMIT then
                    invoke dev.dev_sys_fs_tx_commit
                elseif num == sc.SYS_FS_TX_ABORT then
                    invoke dev.dev_sys_fs_tx_abort
                elseif num == sc.SYS_FILE_AS_VMO then
                    invoke dev.dev_sys_file_as_vmo

                // Devices (0x60..0x64)
                elseif num == sc.SYS_DEV_OPEN then
                    invoke dev.dev_sys_open
                elseif num == sc.SYS_DEV_QUERY then
                    invoke dev.dev_sys_query
                elseif num == sc.SYS_DEV_CONTROL then
                    invoke dev.dev_sys_control
                elseif num == sc.SYS_DEV_LEASE_ACQUIRE then
                    invoke dev.dev_sys_lease_acquire
                elseif num == sc.SYS_DEV_LEASE_REVOKE then
                    invoke dev.dev_sys_lease_revoke
                else
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                end
            end
            ret
        end
end
