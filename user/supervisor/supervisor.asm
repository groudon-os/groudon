// user/supervisor/supervisor.asm — Groudon Bare-Metal PID 1 (overseer) & M4/B3 Userspace Verification Suite
// Spec: docs/spec/12-overseer-bare-metal-init.md, 09-bringup-milestones-and-verification.md §3
// Compiled with NO `org` -> emits GEX_KIND_USER + GEX_F_PIC strict W^X userspace image!
// Pre-wired boot handles:
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Root Job,
//   Slot 3 = Sealed m4_check.gex VmObj, Slot 4 = Console Stream

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/trap_types.asm" as tt
import "l0/syspage.asm" as spg
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/abi/gex.asm" as gex_abi
import "user/lib/system_calls.asm" as usys

if_arch x86
    bits 64
end

export _start

H_SELF_PROC     = (1 << 16) | 0
H_SELF_SPACE    = (1 << 16) | 1
H_ROOT_JOB      = (1 << 16) | 2
H_CHECK_IMG     = (1 << 16) | 3
H_CONSOLE       = (1 << 16) | 4
H_INITRD        = (1 << 16) | 5

SHARED_WORK_A   = 0
SHARED_WORK_B   = 8
SHARED_STOP     = 16
SHARED_READY    = 24
SHARED_SENTINEL = 32
SHARED_FUTEX    = 64

region rodata, alloc, align=8
msg_boot:       byte "[OVERSEER] PID 1 online in Ring 3/EL0!\n", 0
msg_t1_ok:      byte "[OVERSEER] PASS 1/6 syspage_seqlock_monotonic\n", 0
msg_t2_ok:      byte "[OVERSEER] PASS 2/6 handles_and_syscall_matrix\n", 0
msg_t3_ok:      byte "[OVERSEER] PASS 3/6 zero_overcommit_wx_and_quotas\n", 0
msg_t4_ok:      byte "[OVERSEER] PASS 4/6 job_fair_smp_sched_8vs1\n", 0
msg_t5_ok:      byte "[OVERSEER] PASS 5/6 cross_va_futex_timeout_and_unmap\n", 0
msg_t6_ok:      byte "[OVERSEER] PASS 6/6 b3_guard_page_and_immutable_fault_record\n", 0
msg_all_ok:     byte "[OVERSEER] ALL M4 + B3 USERSPACE CHECKS PASSED!\n", 0
msg_m5_1:       byte "[OVERSEER] PASS M5 1/6 b4_exit_before_bind_and_coalesce\n", 0
msg_m5_2:       byte "[OVERSEER] PASS M5 2/6 b4_port_cancel_vs_timer_smp_race\n", 0
msg_m5_3:       byte "[OVERSEER] PASS M5 3/6 b4_cq_saturation_and_fault_preserve\n", 0
msg_m5_4:       byte "[OVERSEER] PASS M5 4/6 channel_move_on_enqueue_and_drain\n", 0
msg_m5_5:       byte "[OVERSEER] PASS M5 5/6 bytestream_duplex_flood_and_abort\n", 0
msg_m5_6:       byte "[OVERSEER] PASS M5 6/6 overseer_single_port_and_console\n", 0
msg_m5_all:     byte "[OVERSEER] ALL M5 + B4 + CONSOLE CHECKS PASSED!\n", 0
msg_m6_1:       byte "[OVERSEER] PASS M6 1/7 virtio_rng_and_dev_query\n", 0
msg_m6_2:       byte "[OVERSEER] PASS M6 2/7 dmabuf_sg_virtio_blk_and_lease\n", 0
msg_m6_3:       byte "[OVERSEER] PASS M6 3/7 gfs_cow_tx_conflict_confinement_and_vmo\n", 0
msg_m6_4:       byte "[OVERSEER] PASS M6 4/7 b2_gfs_torn_superblock_and_power_cut\n", 0
msg_m6_5:       byte "[OVERSEER] PASS M6 5/7 display_2credit_honest_fb_and_input_overflow\n", 0
msg_m6_6:       byte "[OVERSEER] PASS M6 6/7 b1_2window_compositor_and_lease_revoke\n", 0
msg_m6_7:       byte "[OVERSEER] PASS M6 7/7 b5_wedge_quarantine_on_proc_kill\n", 0
msg_m6_all:     byte "[OVERSEER] ALL M6 STORAGE + DISPLAY + B1/B2/B5 CHECKS PASSED!\n", 0
msg_neta_1:     byte "[OVERSEER-A] PASS 1/3 netd_online_and_rt1_udp_received\n", 0
msg_neta_2:     byte "[OVERSEER-A] PASS 2/3 netd_killed_bytestream_aborted_err_peer_closed\n", 0
msg_neta_3:     byte "[OVERSEER-A] PASS 3/3 netd_restarted_and_rt2_tcp_received\n", 0
msg_netb_ok:    byte "[OVERSEER-B] PASS netd_client_arp_rt1_and_post_restart_rt2\n", 0
msg_m7_1:       byte "[OVERSEER] PASS M7 1/4 ring_attach_hardening_and_single_drain_mode\n", 0
msg_m7_2:       byte "[OVERSEER] PASS M7 2/4 ring_monotonic_index_and_midbatch_tail_safety\n", 0
msg_m7_3:       byte "[OVERSEER] PASS M7 3/4 smp_toctou_mutator_torture_4cpu\n", 0
msg_m7_4:       byte "[OVERSEER] PASS M7 4/4 spsc_ring_vs_submit_batch_2x_benchmark\n", 0
msg_m7_all:     byte "[OVERSEER] ALL M7 SPSC PORT RING + HYDRO PILOT CHECKS PASSED!\n", 0
msg_k_online:   byte "[supervisor] Groudon supervisor ready\n", 0
msg_k_spawn:    byte "[supervisor] starting shell\n", 0
msg_k_crash:    byte "[supervisor] shell crashed; restarting\n", 0
msg_k_clean:    byte "[supervisor] shell exited; powering off\n", 0
msg_k_poff:     byte "[supervisor] powering off\n", 0
msg_k_st_pre:   byte "supervisor=ready shell=ready restarts=", 0
msg_k_ok_rng:   byte "random generator ready\n", 0
msg_k_unavail:  byte "unavailable\n", 0
msg_k_unknown:  byte "unknown\n", 0
msg_k_ok:       byte "ok\n", 0
msg_k_err:      byte "err\n", 0
str_verb_status: byte "status", 0
str_verb_poff:  byte "power off", 0
str_verb_halt:  byte "halt", 0
str_verb_askrng: byte "random", 0
str_verb_spawn_pfx: byte "start ", 0
str_verb_spawn_clock: byte "start clock", 0
str_verb_spawn_kahlua: byte "start lua", 0
str_verb_spawn_bin: byte "start /apps/", 0
str_verb_open_pfx:  byte "open ", 0
str_verb_open_about: byte "open about", 0
str_verb_open_uikit: byte "open uikit", 0
str_verb_open_canvas: byte "open canvas", 0
str_verb_open_bin:  byte "open /apps/", 0
str_agent_gex:  byte "agent.gex", 0
str_netd_gex:   byte "network.gex", 0
str_init_lua:   byte "startup.lua", 0
str_desk_grd:   byte "desktop.grd", 0
str_icon_shd:   byte "icons/00.gvp", 0
str_icons_toml: byte "icons.toml", 0
msg_k_ledg_ok:  byte "[supervisor] saved /icons.toml\n", 0
str_clock_gex:  byte "clock.gex", 0
str_kahlua_gex: byte "lua.gex", 0
str_about_gex:  byte "about.gex", 0
str_uikit_gex:  byte "uikit.gex", 0
str_canvas_gex: byte "canvas.gex", 0
str_fbterm_gex: byte "screen.gex", 0
msg_k_agent:    byte "[supervisor] AI helper ready (no file or screen access)\n", 0
msg_k_netd:     byte "[supervisor] network ready\n", 0
msg_k_fbterm:   byte "[supervisor] display ready\n", 0
msg_k_gfs_ok:   byte "[supervisor] disk ready\n", 0
msg_k_gfs_eph:  byte "[supervisor] no disk found; files will not be saved\n", 0
str_gfs_alpha:  byte "alpha.txt", 0
str_gfs_beta:   byte "beta.txt", 0
str_gfs_bad1:   byte "/etc", 0
str_gfs_bad2:   byte "../x", 0
str_gfs_bad3:   byte "a/../b", 0
str_gfs_v1:     byte "GROUDON-GFS-V1!", 0
str_gfs_v2:     byte "ATOMIC-PAIR-OK!", 0
str_gfs_cut1:   byte "CUT1-UNSEEN-!!", 0
str_gfs_torn:   byte "TORN-SB-BAD-!!", 0
str_gfs_gen3:   byte "GEN3-SURVIVED!!", 0
msg_fail:       byte "[OVERSEER] FAIL step=", 0
msg_nl:         byte "\n", 0
end

region bss, write, nobits, align=16
    quota_buf:  reserve u8[st.JobQuotaDesc.SIZE]
    desc_buf:   reserve u8[st.ProcSpawnDesc.SIZE]
    grants_buf: reserve u8[8 * st.HandleGrant.SIZE]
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
    // M5 + B4 scratch & worker stacks
    m5_ev_buf:  reserve u8[8 * ipc.PortEvent.SIZE]
    m5_ends:    reserve u64[2]
    m5_desc:    reserve u8[ipc.ChanMsgDesc.SIZE]
    m5_grants:  reserve u8[2 * st.HandleGrant.SIZE]
    m5_rx_h:    reserve u64[8]
    m5_tx_buf:  reserve u8[1024]
    m5_rx_buf:  reserve u8[1024]
    m5_race_pt: reserve u64
    m5_race_id: reserve u64
    m5_race_go: reserve u64
    m5_race_rc: reserve u64
    m5_race_dn: reserve u64
    m5_race_sk: reserve u8[4096]
    m5_wr_h:    reserve u64
    m5_wr_dn:   reserve u64
    m5_wr_sk:   reserve u8[4096]
    // M6 device scratch
    m6_info:    reserve u8[devt.DevInfo.SIZE]
    m6_io_sq:   reserve u8[4 * ipc.IoSubmitEntry.SIZE]
    m6_rng:     reserve u8[64]
    m6_txop:    reserve u8[devt.FsTxOp.SIZE]
    m6_fstat:   reserve u8[devt.FileStat.SIZE]
    m6_dents:   reserve u8[128]
    m6_gfs_pt:  reserve u64
    m6_gfs_blk: reserve u64
    m6_gfs_dir: reserve u64
    m6_preq:    reserve u8[devt.PresentReq.SIZE]
    m6_isnap:   reserve u8[devt.InputOverflowSnapshot.SIZE]
    m6_comp_ch: reserve u64[2]
    m6_comp_pr: reserve u64[2]
    // M7 SPSC ring & TOCTOU mutator state
    m7_sq_va:   reserve u64
    m7_cq_va:   reserve u64
    m7_sq_vmo:  reserve u64
    m7_cq_vmo:  reserve u64
    m7_blk_h:   reserve u64
    m7_dma_h:   reserve u64
    m7_stop:    reserve u64
    m7_done:    reserve u64
    m7_base_ns: reserve u64
    m7_ring_ns: reserve u64
    m7_sq_ent:  reserve u8[ipc.IoSubmitEntry.SIZE]
    m7_mut_stk: reserve u8[4096]
    // PID 1 supervisor (entry_arg == 0) state
    k_restarts:     reserve u64
    k_job_h:        reserve u64
    k_proc_h:       reserve u64
    k_ctl_h:        reserve u64
    k_msg_buf:      reserve u8[256]
    k_rep_buf:      reserve u8[256]
    k_gr_one:       reserve u8[st.HandleGrant.SIZE]
    k_chan_desc:    reserve u8[ipc.ChanMsgDesc.SIZE]
    k_h_rx:         reserve u64[8]
    k_h_tx:         reserve u64[2]
    k_initrd_va:    reserve u64
    k_agent_img_h:  reserve u64
    k_netd_img_h:   reserve u64
    k_clock_img_h:  reserve u64
    k_kahlua_img_h: reserve u64
    k_net_dev_h:    reserve u64
    k_netd_job_h:   reserve u64
    k_netd_proc_h:  reserve u64
    k_agent_job_h:  reserve u64
    k_agent_proc_h: reserve u64
    k_agent_sh:     reserve u64
    k_net_a_cli:    reserve u64
    k_net_s_cli:    reserve u64
    k_blk_dev_h:    reserve u64
    k_gfs_root_h:   reserve u64
    k_gfs_stat_buf: reserve u8[devt.FileStat.SIZE]
    k_shd_path:     reserve u8[16]
    k_shd_sizes:    reserve u64[32]
    k_ledger_buf:   reserve u8[4096]
    k_ledger_txop:  reserve u8[devt.FsTxOp.SIZE]
    k_ledger_ev:    reserve u8[ipc.PortEvent.SIZE]
    k_init_lua_h:   reserve u64
    k_rng_dev_h:    reserve u64
    k_ent_vmo_h:    reserve u64
    k_rng_buf:      reserve u8[64]
    k_fbterm_img_h: reserve u64
    k_about_img_h:  reserve u64
    k_uikit_img_h:  reserve u64
    k_canvas_img_h: reserve u64
    k_screen_ctl_h: reserve u64
    k_open_hdr:     reserve u8[16]
    k_disp_dev_h:   reserve u64
    k_in_dev_h:     reserve u64
    k_fbterm_job_h: reserve u64
    k_fbterm_proc_h: reserve u64
    k_fb_sh_con:    reserve u64
end

region text, exec, align=16
    // supervisor_scale_quota(arg0=min_bytes, arg1=ram_shift, arg2=max_bytes) -> ret0=page-aligned quota
    // Scales Job memory quota proportionally from live GroudonSysPage.mem_total_bytes!
    align 4
    supervisor_scale_quota:
        do
            let in_min @ abi.arg0, in_sh @ abi.arg1, in_max @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            movi @t0, typ.SYSPAGE_VA
            t1 = mem64[t0 + spg.GroudonSysPage.mem_total_bytes]
            if_arch x86
                mov ecx, @in_sh:32
                shr @t1, cl
            elseif_arch aarch64
                lsr @t1, @t1, @in_sh
            end
            movi @t0, typ.PAGE_MASK
            t1 &= t0
            if t1 <u in_min then
                t1 := in_min
            end
            if t1 >u in_max then
                t1 := in_max
            end
            r0 := t1
            ret
        end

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

    // unmap_waiter_thread(arg0=futex_va) — parks in futex_wait until overseer vm_unmaps the VMA -> expects ERR_FAULT!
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

        r_a = a0                                // preserve entry_arg (1=M4, 2=M5)
        addr @a0, msg_boot
        invoke log_cstr

        // If entry_arg == 0 (normal initrd boot, no --ktest flag), run PID 1 supervisor!
        if r_a == 0 then
            invoke run_pid1_supervisor
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 2 (--ktest=m5), jump to full M5 + B4 + Console suite!
        if r_a == 2 then
            invoke run_m5_suite
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 3 (--ktest=m6), jump to M6 VirtIO + DmaBuf + GFS + Display + B1/B2/B5 suite!
        if r_a == 3 then
            invoke run_m6_suite
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 4 (--ktest=m6a), Guest A netd server + crash-restart supervisor!
        if r_a == 4 then
            invoke run_m6_net_guest_a
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 5 (--ktest=m6b), Guest B netd client supervisor!
        if r_a == 5 then
            invoke run_m6_net_guest_b
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end
        // If entry_arg == 6 (--ktest=m7), M7 SPSC Port Ring + Hydro Pilot + 2x Bench suite!
        if r_a == 6 then
            invoke run_m7_suite
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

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
        // Create shared 4 KiB VmObj and map in overseer at VA_1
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

    // ---- M5 Helper Thread 1: Cross-CPU port_cancel Racer (B4 Matrix #2) ----
    align 4
    m5_cancel_racer_thread:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
        .rc_wait:
            addr @t0, m5_race_go
            t1 = mem64[t0]
            if t1 == 0 then
                a0 = sc.SYS_THREAD_YIELD
                invoke usys.u_syscall5
                goto .rc_wait
            end
            if t1 == 2 then
                a0 = sc.SYS_THREAD_EXIT
                invoke usys.u_syscall5
            end
            // Reset trigger and race port_cancel(m5_race_pt, m5_race_id, 0) against live timer expiry!
            t1 = 0
            mem64[t0] = t1
            a0 = sc.SYS_PORT_CANCEL
            addr @t0, m5_race_pt
            a1 = mem64[t0]
            addr @t0, m5_race_id
            a2 = mem64[t0]
            a3 = 0
            invoke usys.u_syscall5
            addr @t0, m5_race_rc
            mem64[t0] = r1
            addr @t0, m5_race_dn
            t1 = 1
            mem64[t0] = t1
            goto .rc_wait
        end

    // ---- M5 Helper Thread 2: Full-Duplex 32 KiB ByteStream Flood Writer ----
    align 4
    m5_stream_writer_thread:
        do
            let sent @ abi.s0, sh @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, m5_wr_h
            sh = mem64[t0]
            // Fill 1024 B deterministic pattern buffer
            addr @t0, m5_tx_buf
            i = 0
            while i <u 1024 do
                t1 = i
                t1 &= 0xff
                a3 = 0xa5
                t1 ^= a3
                mem8[t0 + i] = t1
                i += 1
            end
            sent = 0
            movi @t1, 32768
            while sent <u t1 do
                i = sent
                i &= 1023
                a0 = sc.SYS_STREAM_WRITE
                a1 := sh
                addr @a2, m5_tx_buf
                a2 += i
                a3 = 1024
                a3 -= i
                invoke usys.u_syscall5
                if r1 == err.OK then
                    sent += r0
                else
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                end
                movi @t1, 32768
            end
            // Half-close WR side so reader observes clean (0, OK) EOF after draining all 32 KiB!
            a0 = sc.SYS_STREAM_HALF_CLOSE
            a1 := sh
            a2 = ipc.STREAM_SHUT_WR
            invoke usys.u_syscall5
            addr @t0, m5_wr_dn
            t1 = 1
            mem64[t0] = t1
            a0 = sc.SYS_THREAD_EXIT
            invoke usys.u_syscall5
        end

    // =========================================================================
    // run_m5_suite() — Complete M5 + B4 + Console + Single-Port overseer Suite!
    // =========================================================================
    align 4
    run_m5_suite:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // -------------------------------------------------------------
                // M5 TEST 1/6: B4 Matrix #1 — port_bind on Already-Exited Proc
                //              + Exit Status Preservation + Channel Coalescing!
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                r_a := r0                               // port_h

                // Spawn Mode 11 child (exits immediately with exit_status = 42!)
                addr @t0, desc_buf
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 11
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                r_b := r0                               // exited_child_h

                // Wait until child ALREADY exited, verify reason==FAULT_NONE & exit_status==42!
                a0 := r_b
                addr @a1, frec1_buf
                invoke wait_proc_done
                if r0 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, frec1_buf
                t1:32 = mem32[t0 + tt.FaultRecord.reason]
                if t1:32 ~= tt.FAULT_NONE then
                    a0 = 'A'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                if t1:32 ~= 42 then
                    a0 = 'A'
                    invoke fail_step
                end

                // Now call port_bind AFTER exit -> MUST immediately emit PORT_EV_READY!
                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_b
                a3 = ipc.SIG_PROC_TERMINATED
                movi @a4, 0x11112222
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 4
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                if r0 ~= 1 then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1 = mem64[t0 + ipc.PortEvent.user_key]
                movi @a0, 0x11112222
                if t1 ~= a0 then
                    a0 = 'A'
                    invoke fail_step
                end
                t1 = mem16[t0 + ipc.PortEvent.kind]
                if t1 ~= ipc.PORT_EV_READY then
                    a0 = 'A'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= ipc.SIG_PROC_TERMINATED then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5

                // Also verify data-before-bind + EV_F_COALESCED on ChannelEnd!
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // end0
                r_c = mem64[t0 + 8]                     // end1
                // Send 1 msg BEFORE port_bind
                addr @t0, m5_desc
                addr @t1, m5_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 4
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                // Bind end1 -> immediately queues PORT_EV_READY!
                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_c
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                movi @a4, 0x22223333
                a5 = 0
                invoke usys.u_syscall5
                // Send 2nd msg BEFORE draining -> coalesces into same slot with EV_F_COALESCED!
                a0 = sc.SYS_CHAN_SEND
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 4
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = 'A'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1 = mem16[t0 + ipc.PortEvent.flags]
                t1 &= ipc.EV_F_COALESCED
                if t1 == 0 then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m5_1
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 2/6: B4 Matrix #2 — port_cancel Racing Live port_timer
                //              on -smp 4 (100 iterations, strictly 1 terminal event!)
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_a := r0
                addr @t0, m5_race_pt
                mem64[t0] = r_a
                t1 = 0
                addr @t0, m5_race_go
                mem64[t0] = t1
                addr @t0, m5_race_dn
                mem64[t0] = t1

                a0 = sc.SYS_THREAD_CREATE
                movi @a1, H_SELF_PROC
                addr @a2, m5_cancel_racer_thread
                addr @a3, m5_race_sk
                movi @t0, 4080
                a3 += t0
                a4 = 0
                invoke usys.u_syscall5

                r_b = 0                                 // iteration counter (0..99)
                while r_b <u 100 do
                    a0 = sc.SYS_CLOCK_MONOTONIC
                    invoke usys.u_syscall5
                    // Vary deadline between +0 ns (already expired!) and +2 ms (cancel wins!)
                    t0 = r_b
                    t0 &= 3
                    if t0 == 0 then
                        a2 := r0                        // immediate expiry
                    elseif t0 == 1 then
                        movi @t1, 100000                // +100 us
                        a2 = r0
                        a2 += t1
                    else
                        movi @t1, 5000000               // +5 ms
                        a2 = r0
                        a2 += t1
                    end
                    a0 = sc.SYS_PORT_TIMER
                    a1 := r_a
                    a3 := r_b                           // user_key = iter
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'B'
                        invoke fail_step
                    end
                    r_c := r0                           // req_id

                    // Release racer thread on another CPU to race port_cancel!
                    addr @t0, m5_race_id
                    mem64[t0] = r_c
                    addr @t0, m5_race_dn
                    t1 = 0
                    mem64[t0] = t1
                    addr @t0, m5_race_go
                    t1 = 1
                    mem64[t0] = t1

                    // Wait for racer to finish port_cancel
                    addr @t0, m5_race_dn
                    t1 = mem64[t0]
                    while t1 == 0 do
                        a0 = sc.SYS_THREAD_YIELD
                        invoke usys.u_syscall5
                        addr @t0, m5_race_dn
                        t1 = mem64[t0]
                    end

                    // Drain strictly ONE terminal event for req_id!
                    a0 = sc.SYS_PORT_WAIT
                    a1 := r_a
                    addr @a2, m5_ev_buf
                    a3 = 4
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 1 then
                        a0 = 'B'
                        invoke fail_step
                    end
                    addr @t0, m5_ev_buf
                    t1 = mem64[t0 + ipc.PortEvent.req_id]
                    if t1 ~= r_c then
                        a0 = 'B'
                        invoke fail_step
                    end
                    // Cross-check return code vs event status: cancel==OK <-> ERR_CANCELED, cancel==ERR_NOT_FOUND <-> OK!
                    addr @a0, m5_race_rc
                    a1 = mem64[a0]
                    t1:32 = mem32[t0 + ipc.PortEvent.status]
                    if a1 == err.OK then
                        a2 = err.ERR_CANCELED
                        if t1:32 ~= a2:32 then
                            a0 = 'B'
                            invoke fail_step
                        end
                    else
                        if t1:32 ~= err.OK then
                            a0 = 'B'
                            invoke fail_step
                        end
                    end
                    r_b += 1
                end
                // Stop racer thread & close port
                addr @t0, m5_race_go
                t1 = 2
                mem64[t0] = t1
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m5_2
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 3/6: B4 Matrix #3 — CQ Saturation (ERR_AGAIN, 0 drops)
                //              & port_wait ERR_FAULT Event Preservation!
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8                                  // exact cap = 8
                a3 = 0
                invoke usys.u_syscall5
                r_a := r0

                // Arm 8 immediately-expiring timers -> fills all 8 CQ slots!
                r_b = 0
                while r_b <u 8 do
                    a0 = sc.SYS_PORT_TIMER
                    a1 := r_a
                    a2 = 1                              // already elapsed
                    a3 := r_b
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'C'
                        invoke fail_step
                    end
                    r_b += 1
                end
                // 9th timer MUST fail synchronously with ERR_AGAIN!
                a0 = sc.SYS_PORT_TIMER
                a1 := r_a
                a2 = 1
                a3 = 99
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 ~= t1 then
                    a0 = 'C'
                    invoke fail_step
                end
                // Calling port_wait with invalid user buffer -> ERR_FAULT with ZERO lost events!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                a2 = 0x100                              // unmapped null-guard address!
                a3 = 8
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_FAULT
                if r1 ~= t1 then
                    a0 = 'C'
                    invoke fail_step
                end
                // Now drain all 8 preserved events cleanly!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 8
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 8 then
                    a0 = 'C'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m5_3
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 4/6: ChannelEnd Atomic Move-on-Enqueue, ERR_RANGE,
                //              ERR_AGAIN Preservation & Drain-Before-PEER_CLOSED!
                // -------------------------------------------------------------
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 2                                  // depth = 2
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]                     // tx_end
                r_b = mem64[t0 + 8]                     // rx_end

                // Create a VmObj handle to move across the channel!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0                               // vmo_h1
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                r_d := r0                               // vmo_h2 (for full-queue preservation test!)

                // Attempt send with flags == 0 (missing GRANT_MOVE) -> ERR_INVAL!
                addr @t0, m5_grants
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 0
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // missing GRANT_MOVE!
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, m5_desc
                addr @t1, m5_tx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                addr @t1, m5_grants
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Valid GRANT_MOVE send #1 (8 bytes + moved vmo_h1)
                addr @t0, m5_tx_buf
                movi @t1, 0x1122334455667788
                mem64[t0] = t1
                addr @t0, m5_grants
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                // Verify vmo_h1 was atomically removed from sender table (-> ERR_BAD_HANDLE)!
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := r_c
                invoke usys.u_syscall5
                t1 = err.ERR_BAD_HANDLE
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Send #2 (0 handles, 8 bytes) -> fills depth=2 queue!
                addr @t0, m5_desc
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end

                // Send #3 with vmo_h2 on FULL queue -> ERR_AGAIN leaving vmo_h2 100% INTACT!
                addr @t0, m5_grants
                mem64[t0 + st.HandleGrant.src_handle] = r_d
                addr @t0, m5_desc
                t1 = 1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_SEND
                a1 := r_a
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := r_d
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end

                // Close tx_end BEFORE receiving -> receiver MUST drain both queued msgs before ERR_PEER_CLOSED!
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5

                // Undersized recv buffer (bytes_len = 4 < 8) -> ERR_RANGE leaving msg #1 queued!
                addr @t0, m5_desc
                addr @t1, m5_rx_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                addr @t1, m5_rx_h
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 4
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 8
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_RANGE
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Full recv #1 -> receives 8 bytes + 1 moved VmObj handle!
                addr @t0, m5_desc
                t1 = 64
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                // Verify packed (8 | (1 << 32)) + payload + received handle inspectable!
                t0 = r0
                movi @t1, 0xffffffff
                t0 &= t1
                if t0 ~= 8 then
                    a0 = 'D'
                    invoke fail_step
                end
                t0 = r0
                t0 >>= 32
                if t0 ~= 1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m5_rx_h
                a1 = mem64[t0]
                a0 = sc.SYS_HANDLE_INSPECT
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                // Drain msg #2, then 3rd recv MUST return ERR_PEER_CLOSED!
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_CHAN_RECV
                a1 := r_b
                addr @a2, m5_desc
                invoke usys.u_syscall5
                t1 = err.ERR_PEER_CLOSED
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_m5_4
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 5/6: ByteStream 32 KiB Flood Through 4 KiB Ring +
                //              STREAM_SHUT_WR Clean EOF + STREAM_ABORT + SHUT_RD!
                // -------------------------------------------------------------
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE                      // 4 KiB ring!
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'E'
                    invoke fail_step
                end
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]                     // writer end
                r_b = mem64[t0 + 8]                     // reader end

                addr @t0, m5_wr_h
                mem64[t0] = r_a
                addr @t0, m5_wr_dn
                t1 = 0
                mem64[t0] = t1

                a0 = sc.SYS_THREAD_CREATE
                movi @a1, H_SELF_PROC
                addr @a2, m5_stream_writer_thread
                addr @a3, m5_wr_sk
                movi @t0, 4080
                a3 += t0
                a4 = 0
                invoke usys.u_syscall5

                // Drain all 32 KiB, verify EVERY byte matches (idx & 0xFF) ^ 0xA5, then observe clean (0, OK) EOF!
                r_c = 0                                 // total bytes verified
            .st_drain:
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 1024
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 == 0 then
                        goto .st_eof
                    end
                    // Verify every received byte
                    r_d = 0
                    addr @a2, m5_rx_buf
                    while r_d <u r0 do
                        t0 = mem8[a2 + r_d]
                        t1 = r_c
                        t1 &= 0xff
                        a3 = 0xa5
                        t1 ^= a3
                        if t0 ~= t1 then
                            a0 = 'E'
                            invoke fail_step
                        end
                        r_c += 1
                        r_d += 1
                    end
                    goto .st_drain
                end
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .st_drain
                end
                a0 = 'E'
                invoke fail_step
            .st_eof:
                movi @t1, 32768
                if r_c ~= t1 then
                    a0 = 'E'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5

                // Verify STREAM_ABORT overrides buffered bytes -> immediate ERR_PEER_CLOSED!
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]
                r_b = mem64[t0 + 8]
                a0 = sc.SYS_STREAM_WRITE
                a1 := r_a
                addr @a2, m5_tx_buf
                a3 = 64
                invoke usys.u_syscall5
                a0 = sc.SYS_STREAM_HALF_CLOSE
                a1 := r_a
                a2 = ipc.STREAM_ABORT
                invoke usys.u_syscall5
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_PEER_CLOSED
                if r1 ~= t1 then
                    a0 = 'E'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                addr @a0, msg_m5_5
                invoke log_cstr

                // -------------------------------------------------------------
                // M5 TEST 6/6: overseer Single-Port Supervision + Console Pairing
                //              (ByteStream 8 KiB flood + ChannelEnd CON_RESIZE)
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_a := r0                               // overseer's ONE Port!

                // Create Console ByteStream [con_k, con_c] and Control ChannelEnd [ctl_k, ctl_c]
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // con_k (overseer)
                r_c = mem64[t0 + 8]                     // con_c (moved to child Slot 3!)

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_d = mem64[t0 + 0]                     // ctl_k (overseer)
                r_e = mem64[t0 + 8]                     // ctl_c (moved to child Slot 4!)

                // Pre-wire HandleGrant[0..1] with GRANT_MOVE!
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_e
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 10                                 // Mode 10: Console child!
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'F'
                    invoke fail_step
                end
                r_c := r0                               // child_proc_h (con_c was moved!)

                // Bind con_k (key=1), ctl_k (key=2), child_proc_h (key=3) to overseer's single Port!
                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_b
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_d
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = 2
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 := r_a
                a2 := r_c
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = 3
                a5 = 0
                invoke usys.u_syscall5

                // Single-Port Event Loop: wait for "ready", send CON_RESIZE, drain 8 KiB, send "stop", observe exit=7!
                r_e = 0                                 // console bytes drained (target 8192)
            .k_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := r_a
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'F'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1 = mem64[t0 + ipc.PortEvent.user_key]
                if t1 == 2 then
                    // Control channel readable -> read "ready" and send CON_RESIZE(120x40)!
                    addr @a2, m5_desc
                    addr @t0, m5_rx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 0
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 64
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    a0 = sc.SYS_CHAN_RECV
                    a1 := r_d
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        // Send ConsoleResizeMsg (120 x 40)
                        addr @t0, m5_tx_buf
                        t1 = ipc.CON_RESIZE
                        mem32[t0 + ipc.ConsoleResizeMsg.kind] = t1:32
                        t1 = 120
                        mem16[t0 + ipc.ConsoleResizeMsg.cols] = t1
                        t1 = 40
                        mem16[t0 + ipc.ConsoleResizeMsg.rows] = t1
                        movi @t1, 960
                        mem32[t0 + ipc.ConsoleResizeMsg.px_w] = t1:32
                        movi @t1, 640
                        mem32[t0 + ipc.ConsoleResizeMsg.px_h] = t1:32
                        addr @a2, m5_desc
                        mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                        t1 = ipc.ConsoleResizeMsg.SIZE
                        mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                        t1 = 0
                        mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                        a0 = sc.SYS_CHAN_SEND
                        a1 := r_d
                        invoke usys.u_syscall5
                    end
                    goto .k_loop
                elseif t1 == 1 then
                    // Console ByteStream readable -> drain until EAGAIN!
                .con_drain:
                    a0 = sc.SYS_STREAM_READ
                    a1 := r_b
                    addr @a2, m5_rx_buf
                    a3 = 1024
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 ~= 0 then
                            r_e += r0
                            movi @t1, 8192
                            if r_e == t1 then
                                // All 8 KiB console output drained -> send "stop" on ctl_k!
                                addr @t0, m5_tx_buf
                                t1 = 's'
                                mem8[t0 + 0] = t1
                                t1 = 't'
                                mem8[t0 + 1] = t1
                                t1 = 'o'
                                mem8[t0 + 2] = t1
                                t1 = 'p'
                                mem8[t0 + 3] = t1
                                addr @a2, m5_desc
                                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                                t1 = 4
                                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                                t1 = 0
                                mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                                a0 = sc.SYS_CHAN_SEND
                                a1 := r_d
                                invoke usys.u_syscall5
                            end
                            goto .con_drain
                        end
                    end
                    goto .k_loop
                elseif t1 == 3 then
                    // Child terminated! Verify 8 KiB received + FaultRecord (FAULT_NONE, exit_status == 7)!
                    movi @t1, 8192
                    if r_e ~= t1 then
                        a0 = 'F'
                        invoke fail_step
                    end
                    a0 = sc.SYS_PROC_FAULT_INFO
                    a1 := r_c
                    addr @a2, frec1_buf
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'F'
                        invoke fail_step
                    end
                    addr @t0, frec1_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.reason]
                    if t1:32 ~= tt.FAULT_NONE then
                        a0 = 'F'
                        invoke fail_step
                    end
                    t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                    if t1:32 ~= 7 then
                        a0 = 'F'
                        invoke fail_step
                    end
                    // Because child's ctl_c was GRANT_MOVEd and closed on exit, ctl_k MUST see ERR_PEER_CLOSED!
                    addr @a2, m5_desc
                    addr @t0, m5_rx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 64
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    a0 = sc.SYS_CHAN_RECV
                    a1 := r_d
                    invoke usys.u_syscall5
                    t1 = err.ERR_PEER_CLOSED
                    if r1 ~= t1 then
                        a0 = 'F'
                        invoke fail_step
                    end
                    goto .m5_done
                end
                goto .k_loop

            .m5_done:
                addr @a0, msg_m5_6
                invoke log_cstr
                addr @a0, msg_m5_all
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // run_m6_suite() — M6 Commit 1: Modern VirtIO-Rng/Blk, DmaBuf SG, Lease & B5!
    // =========================================================================
    align 4
    run_m6_suite:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // -------------------------------------------------------------
                // M6 TEST 1/3: Modern VirtIO-Rng entropy + VirtIO-Blk dev_query!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_RNG
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                r_a := r0                               // rng_h

                // Zero m6_rng[0..32) and read 32 bytes from real VirtIO-Rng!
                addr @t0, m6_rng
                t1 = 0
                mem64[t0 + 0] = t1
                mem64[t0 + 8] = t1
                mem64[t0 + 16] = t1
                mem64[t0 + 24] = t1
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_RNG_READ
                addr @a3, m6_rng
                a4 = 32
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                if r0 ~= 32 then
                    a0 = '1'
                    invoke fail_step
                end
                addr @t0, m6_rng
                t1 = mem64[t0 + 0]
                a0 = mem64[t0 + 8]
                t1 |= a0
                a0 = mem64[t0 + 16]
                t1 |= a0
                a0 = mem64[t0 + 24]
                t1 |= a0
                if t1 == 0 then
                    a0 = '1'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5

                // Open DEV_KIND_BLK and inspect DevInfo!
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                r_a := r0                               // blk_h
                a0 = sc.SYS_DEV_QUERY
                a1 := r_a
                addr @a2, m6_info
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end
                addr @t0, m6_info
                t1:32 = mem32[t0 + devt.DevInfo.block_bytes]
                if t1:32 ~= 512 then
                    a0 = '1'
                    invoke fail_step
                end
                t1 = mem64[t0 + devt.DevInfo.cap_bytes]
                movi @a0, 0x400000                      // 4 MiB test disk!
                if t1 ~= a0 then
                    a0 = '1'
                    invoke fail_step
                end
                addr @a0, msg_m6_1
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 2/3: Multi-Page DmaBuf SG Write(FUA)+Flush+Readback + Lease Revoke!
                // -------------------------------------------------------------
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_b := r0                               // port_h

                // Allocate 8 KiB VmObj (2 disjoint physical pages!), map RW, fill pattern!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, 8192
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_c := r0                               // vmo_h

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := r_c
                a3 = 0
                movi @a4, 8192
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_d := r0                               // mapped user VA of 8 KiB VMO

                // Write 8 KiB deterministic pattern (spans 2 disjoint PMM pages!)
                t0 = 0
                movi @a1, 8192
                while t0 <u a1 do
                    t1 = t0
                    t1 &= 0xff
                    a3 = 0x5c
                    t1 ^= a3
                    mem8[r_d + t0] = t1
                    t0 += 1
                    movi @a1, 8192
                end

                // Create DmaBuf (DMA_DIR_BIDIR) pinning both pages!
                a0 = sc.SYS_DMABUF_CREATE
                a1 := r_c
                a2 = 0
                movi @a3, 8192
                a4 = devt.DMA_DIR_BIDIR
                a5 := r_a
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                r_e := r0                               // dma_h

                a0 = sc.SYS_DMABUF_SYNC
                a1 := r_e
                a2 = 0
                movi @a3, 8192
                a4 = devt.DMA_SYNC_FOR_DEV
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end

                // Batch-submit 2 ops: [0] IO_OP_WRITE (8 KiB @ LBA 16 = 8192B, FUA), [1] IO_OP_FLUSH!
                addr @t0, m6_io_sq
                t1 = 0x101
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                mem64[t0 + ipc.IoSubmitEntry.target] = r_a
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = r_e
                t1 = ipc.IO_OP_WRITE
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = devt.BLOCK_F_FUA
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                t1 = 0
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                movi @t1, 8192
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                movi @t1, 8192
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                t0 += ipc.IoSubmitEntry.SIZE
                t1 = 0x102
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                mem64[t0 + ipc.IoSubmitEntry.target] = r_a
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_FLUSH
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_b
                addr @a2, m6_io_sq
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end

                // Wait for both completions and verify OK + BLOCK_CQ_MEDIA!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                if t1:32 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result1]
                if t1 ~= devt.BLOCK_CQ_MEDIA then
                    a0 = '2'
                    invoke fail_step
                end

                // Zero user VMO completely, then IO_OP_READ 8 KiB back from VirtIO-Blk!
                t0 = 0
                t1 = 0
                movi @a1, 8192
                while t0 <u a1 do
                    mem64[r_d + t0] = t1
                    t0 += 8
                end

                addr @t0, m6_io_sq
                t1 = 0x103
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                t1 = ipc.IO_OP_READ
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_b
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                if t1:32 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end

                // Sync FOR_CPU & verify EVERY byte across both disjoint SG pages!
                a0 = sc.SYS_DMABUF_SYNC
                a1 := r_e
                a2 = 0
                movi @a3, 8192
                a4 = devt.DMA_SYNC_FOR_CPU
                invoke usys.u_syscall5
                t0 = 0
                movi @a1, 8192
                while t0 <u a1 do
                    a2 = mem8[r_d + t0]
                    t1 = t0
                    t1 &= 0xff
                    a3 = 0x5c
                    t1 ^= a3
                    if a2 ~= t1 then
                        a0 = '2'
                        invoke fail_step
                    end
                    t0 += 1
                    movi @a1, 8192
                end

                // Acquire lease on blk_h, revoke it, verify stale blk_h fails with ERR_DEVICE_LOST!
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_LEASE_REVOKE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_QUERY
                a1 := r_a
                addr @a2, m6_info
                invoke usys.u_syscall5
                t1 = err.ERR_DEVICE_LOST
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_e
                invoke usys.u_syscall5
                addr @a0, msg_m6_2
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 3/5: Native GFS Format/Mount, Exclusion (ERR_BUSY),
                //              Subtree Confinement (ERR_ACCESS), Atomic Multi-File
                //              Commit, ERR_CONFLICT, dir_list & VMO_KIND_FILE_RO!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'a'
                    invoke fail_step
                end
                r_a := r0                               // blk_h
                addr @t0, m6_gfs_blk
                mem64[t0] = r_a

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_b := r0                               // gfs_port_h
                addr @t0, m6_gfs_pt
                mem64[t0] = r_b

                // Format & mount GFS volume!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_FORMAT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'b'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_MOUNT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'c'
                    invoke fail_step
                end
                r_c := r0                               // root_dir_h
                addr @t0, m6_gfs_dir
                mem64[t0] = r_c

                // Verify duplicate mount & raw exclusive open BOTH return ERR_BUSY!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_MOUNT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = 'd'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 1                                  // exclusive raw open
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = 'e'
                    invoke fail_step
                end

                // Verify strict subtree confinement (leading '/', '..', 'a/../b' -> ERR_ACCESS!)
                a0 = sc.SYS_FILE_OPEN
                a1 := r_c
                addr @a2, str_gfs_bad1
                a3 = 4
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_ACCESS
                if r1 ~= t1 then
                    a0 = 'f'
                    invoke fail_step
                end
                a0 = sc.SYS_FILE_OPEN
                a1 := r_c
                addr @a2, str_gfs_bad2
                a3 = 4
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_ACCESS
                if r1 ~= t1 then
                    a0 = 'g'
                    invoke fail_step
                end
                a0 = sc.SYS_DIR_OPEN
                a1 := r_c
                addr @a2, str_gfs_bad3
                a3 = 6
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_ACCESS
                if r1 ~= t1 then
                    a0 = 'h'
                    invoke fail_step
                end

                // Open TWO concurrent transactions tx1 & tx2 (both anchored at Gen 1!)
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := r_c
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'i'
                    invoke fail_step
                end
                r_d := r0                               // tx1
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := r_c
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'j'
                    invoke fail_step
                end
                r_e := r0                               // tx2 (will hit ERR_CONFLICT!)

                // Stage atomic multi-file create+write in tx1: alpha.txt + beta.txt!
                addr @t0, m6_txop
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_gfs_alpha
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 9
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'k'
                    invoke fail_step
                end
                addr @t0, m6_txop
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_gfs_v1
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                t1 = 15
                mem32[t0 + devt.FsTxOp.data_len] = t1:32
                t1 = 0
                mem32[t0 + devt.FsTxOp.file_off] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'l'
                    invoke fail_step
                end

                addr @t0, m6_txop
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_gfs_beta
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 8
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5
                addr @t0, m6_txop
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_gfs_v2
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                t1 = 15
                mem32[t0 + devt.FsTxOp.data_len] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5

                // Commit tx1 -> expect OK, result0 == Gen 2!
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := r_c
                a2 := r_d
                a3 := r_b
                a4 = 0x201
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'm'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                if t1:32 ~= err.OK then
                    a0 = 'n'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= 2 then
                    a0 = 'o'
                    invoke fail_step
                end

                // Commit stale tx2 (anchored at Gen 1 != 2) -> MUST post ERR_CONFLICT!
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := r_c
                a2 := r_e
                a3 := r_b
                a4 = 0x202
                a5 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                a0 = err.ERR_CONFLICT
                if t1:32 ~= a0:32 then
                    a0 = 'p'
                    invoke fail_step
                end

                // Verify dir_list returns 2 entries, file_stat returns size=15, and file_as_vmo maps exact bytes!
                a0 = sc.SYS_DIR_LIST
                a1 := r_c
                addr @a2, m6_dents
                a3 = 128
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'q'
                    invoke fail_step
                end
                a0 = sc.SYS_FILE_OPEN
                a1 := r_c
                addr @a2, str_gfs_alpha
                a3 = 9
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'r'
                    invoke fail_step
                end
                r_d := r0                               // alpha file_h
                a0 = sc.SYS_FILE_STAT
                a1 := r_d
                addr @a2, m6_fstat
                invoke usys.u_syscall5
                addr @t0, m6_fstat
                t1 = mem64[t0 + devt.FileStat.size_bytes]
                if t1 ~= 15 then
                    a0 = 's'
                    invoke fail_step
                end
                a0 = sc.SYS_FILE_AS_VMO
                a1 := r_d
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 't'
                    invoke fail_step
                end
                r_e := r0                               // ro_vmo_h (also pins Gen 2 extent!)
                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := r_e
                a3 = 0
                movi @a4, 4096
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = 'u'
                    invoke fail_step
                end
                t0 = mem64[r0]                          // first 8 bytes = "GROUDON-"
                addr @a1, str_gfs_v1
                t1 = mem64[a1]
                if t0 ~= t1 then
                    a0 = 'v'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_m6_3
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 4/5: B2 GFS Crash-Recovery Matrix (FI_GFS_POWER_CUT
                //              1=pre-Flush1, 2=torn superblock, 3=pre-Flush2)!
                // -------------------------------------------------------------
                // 4a. Cut 1 (pre-Flush 1): superblocks untouched -> remount stays Gen 2!
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := r_c
                a2 = 0
                invoke usys.u_syscall5
                r_d := r0
                addr @t0, m6_txop
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_gfs_alpha
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 9
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                addr @t1, str_gfs_cut1
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                t1 = 14
                mem32[t0 + devt.FsTxOp.data_len] = t1:32
                t1 = 0
                mem32[t0 + devt.FsTxOp.file_off] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_FI_GFS_CUT
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := r_c
                a2 := r_d
                a3 := r_b
                a4 = 0x203
                a5 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                a0 = err.ERR_IO
                if t1:32 ~= a0:32 then
                    a0 = 'H'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_REMOUNT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'H'
                    invoke fail_step
                end

                // 4b. Cut 2 (TORN superblock Slot 1): CRC32C fails -> remount falls back to Slot 0 (Gen 2)!
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := r_c
                a2 = 0
                invoke usys.u_syscall5
                r_d := r0
                addr @t0, m6_txop
                addr @t1, str_gfs_torn
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_FI_GFS_CUT
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := r_c
                a2 := r_d
                a3 := r_b
                a4 = 0x204
                a5 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_REMOUNT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'H'
                    invoke fail_step
                end

                // 4c. Cut 3 (pre-Flush 2): valid Gen 3 superblock written -> remount recovers Gen 3 intact!
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := r_c
                a2 = 0
                invoke usys.u_syscall5
                r_d := r0
                addr @t0, m6_txop
                addr @t1, str_gfs_gen3
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                t1 = 15
                mem32[t0 + devt.FsTxOp.data_len] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                a1 := r_c
                a2 := r_d
                addr @a3, m6_txop
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_FI_GFS_CUT
                a3 = 3
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := r_c
                a2 := r_d
                a3 := r_b
                a4 = 0x205
                a5 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_b
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_REMOUNT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 3 then
                    a0 = 'H'
                    invoke fail_step
                end
                // Verify alpha.txt on Gen 3 contains "GEN3-SURVIVED!!"
                a0 = sc.SYS_FILE_OPEN
                a1 := r_c
                addr @a2, str_gfs_alpha
                a3 = 9
                a4 = 0
                invoke usys.u_syscall5
                r_d := r0
                a0 = sc.SYS_FILE_AS_VMO
                a1 := r_d
                a2 = 0
                invoke usys.u_syscall5
                a2 := r0
                movi @a0, H_SELF_SPACE
                a1 = 0
                a3 = 0
                movi @a4, 4096
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                t0 = mem64[r0]
                addr @a1, str_gfs_gen3
                t1 = mem64[a1]
                if t0 ~= t1 then
                    a0 = 'H'
                    invoke fail_step
                end

                // Unmount GFS & close handles before B5 permanent wedge test!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_GFS_UNMOUNT
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m6_4
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 5/7: Display (VirtIO-GPU 2D / UEFI GOP WC) Modeset,
                //              2-Credit Backpressure, Honest Feedback, & Input
                //              Overflow Snapshot (0 Lost Key-Ups)!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_DISPLAY
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                r_a := r0                               // disp_h

                // Modeset TEST & COMMIT: valid 640x480 FMT_XRGB8888 -> OK, invalid 0x480 -> ERR_INVAL
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                a3 = 640
                a3 <<= 32
                a3 |= 480
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                a3 = 480                                // width == 0 -> ERR_INVAL!
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                // Odd width -> ERR_INVAL; out-of-range 8192x4320 (> 7680x4320 / 64 MiB) -> ERR_RANGE!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                movi @a3, (641 << 32) | 480
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_MODESET_TEST
                movi @a3, (8192 << 32) | 4320
                a4 = devt.FMT_XRGB8888
                invoke usys.u_syscall5
                t1 = err.ERR_RANGE
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end

                // Allocate 4 KiB display backing VmObj, import into Display endpoint!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, 4096
                a3 = 0
                invoke usys.u_syscall5
                r_b := r0                               // disp_vmo_h
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_a
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                a3 := r_b
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'D'
                    invoke fail_step
                end
                r_c := r0                               // backing_id

                // Create Port with exact cap = 8, fill 7 slots with timers -> only 1 slot free!
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                invoke usys.u_syscall5
                r_d := r0                               // disp_port_h

                // Build valid 64B PresentReq (32x32 XRGB8888, 4096 B)
                addr @t0, m6_preq
                t1 = 0
                a0 = 0
                while a0 <u 64 do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                mem64[t0 + devt.PresentReq.backing_id] = r_c
                t1 = 32
                mem32[t0 + devt.PresentReq.width] = t1:32
                mem32[t0 + devt.PresentReq.height] = t1:32
                t1 = 128
                mem32[t0 + devt.PresentReq.stride_bytes] = t1:32
                t1 = devt.FMT_XRGB8888
                mem16[t0 + devt.PresentReq.format] = t1
                t1 = 501
                mem64[t0 + devt.PresentReq.present_id] = t1

                // Build IoSubmitEntry for IO_OP_PRESENT (buf_off = &m6_preq)
                addr @t0, m6_io_sq
                t1 = 0x301
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                mem64[t0 + ipc.IoSubmitEntry.target] = r_a
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_PRESENT
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                addr @t1, m6_preq
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                t1 = devt.PresentReq.SIZE
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                t1 = 501
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                // First verify PRESENT_REQUIRE_DIRECT returns ERR_UNSUPPORTED on GOP & VirtIO-GPU!
                addr @t0, m6_preq
                t1 = devt.PRESENT_REQUIRE_DIRECT
                mem32[t0 + devt.PresentReq.flags] = t1:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_UNSUPPORTED
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m6_preq
                t1 = 0
                mem32[t0 + devt.PresentReq.flags] = t1:32

                // Verify damage_count > 16 and (damage_count=1, damage_ptr=0) return ERR_INVAL!
                t1 = 17
                mem32[t0 + devt.PresentReq.damage_count] = t1:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m6_preq
                t1 = 1
                mem32[t0 + devt.PresentReq.damage_count] = t1:32
                t1 = 0
                mem64[t0 + devt.PresentReq.damage_ptr] = t1
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                addr @t0, m6_preq
                t1 = 0
                mem32[t0 + devt.PresentReq.damage_count] = t1:32

                // Fill 7 of 8 Port slots -> IO_OP_PRESENT (needs 2 credits!) MUST fail with ERR_AGAIN!
                r_e = 0
                while r_e <u 7 do
                    a0 = sc.SYS_PORT_TIMER
                    a1 := r_d
                    a2 = 1
                    a3 := r_e
                    a4 = 0
                    invoke usys.u_syscall5
                    r_e += 1
                end
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 ~= t1 then
                    a0 = 'D'
                    invoke fail_step
                end
                // Drain all 7 timers, then submit IO_OP_PRESENT -> receives PORT_EV_PRESENT_FB + PORT_EV_BUF_RELEASE!
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 7
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = 'D'
                    invoke fail_step
                end
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'D'
                    invoke fail_step
                end
                // Event 0: honest PORT_EV_PRESENT_FB (kind=6, result0=PF_STATUS_LATCHED, flags=0!)
                addr @t0, m5_ev_buf
                t1 = mem16[t0 + ipc.PortEvent.kind]
                if t1 ~= ipc.PORT_EV_PRESENT_FB then
                    a0 = 'D'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= devt.PF_STATUS_LATCHED then
                    a0 = 'D'
                    invoke fail_step
                end
                // Event 1: terminal PORT_EV_BUF_RELEASE (kind=7, result0=backing_id!)
                t0 += ipc.PortEvent.SIZE
                t1 = mem16[t0 + ipc.PortEvent.kind]
                if t1 ~= ipc.PORT_EV_BUF_RELEASE then
                    a0 = 'D'
                    invoke fail_step
                end
                t1 = mem64[t0 + ipc.PortEvent.result0]
                if t1 ~= r_c then
                    a0 = 'D'
                    invoke fail_step
                end

                // Verify DEV_KIND_INPUT FI_INPUT_SATURATE + DEV_OP_INPUT_SNAPSHOT (0 lost key-ups!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_INPUT
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'I'
                    invoke fail_step
                end
                r_e := r0                               // input_h
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_e
                a2 = devt.DEV_OP_FI_INPUT_SAT
                a3 = 4                                  // HID key usage 4 ('A')
                a4 = 17                                 // 17 dropped events
                invoke usys.u_syscall5
                if r0 ~= 1 then
                    a0 = 'I'
                    invoke fail_step
                end
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_e
                a2 = devt.DEV_OP_INPUT_SNAPSHOT
                addr @a3, m6_isnap
                a4 = 1                                  // ack epoch 1
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'I'
                    invoke fail_step
                end
                addr @t0, m6_isnap
                t1 = mem64[t0 + devt.InputOverflowSnapshot.epoch]
                if t1 ~= 1 then
                    a0 = 'I'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + devt.InputOverflowSnapshot.dropped_count]
                if t1:32 ~= 17 then
                    a0 = 'I'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + devt.InputOverflowSnapshot.key_bitmap_words]
                t1 &= (1 << 4)
                if t1 == 0 then
                    a0 = 'I'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_e
                invoke usys.u_syscall5
                addr @a0, msg_m6_5
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 6/7: B1 2-Window Userspace Compositor (Same Surface/
                //              PresentReq ABI Over ChannelEnd!) + Lease Revoke!
                // -------------------------------------------------------------
                // Spawn 2 Mode-13 compositor clients (each shares disp_vmo_h + its own ChannelEnd!)
                r_e = 0
                while r_e <u 2 do
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 4
                    a3 = 0
                    addr @a4, m5_ends
                    invoke usys.u_syscall5
                    addr @t0, m5_ends
                    t1 = mem64[t0 + 0]                  // comp_end
                    addr @a0, m6_comp_ch
                    mem64[a0 + r_e * 8] = t1
                    t1 = mem64[t0 + 8]                  // client_end -> moved to Slot 4!

                    addr @t0, grants_buf
                    mem64[t0 + st.HandleGrant.src_handle] = r_b
                    a1 = 3
                    mem32[t0 + st.HandleGrant.dst_slot] = a1:32
                    movi @a1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = a1:32
                    a1 = 0                              // dup VMO
                    mem32[t0 + st.HandleGrant.flags] = a1:32
                    mem32[t0 + st.HandleGrant.pad] = a1:32

                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    a1 = 4
                    mem32[t0 + st.HandleGrant.dst_slot] = a1:32
                    movi @a1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = a1:32
                    a1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = a1:32
                    a1 = 0
                    mem32[t0 + st.HandleGrant.pad] = a1:32

                    addr @t0, desc_buf
                    addr @t1, grants_buf
                    mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                    t1 = 2
                    mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                    t1 = 0
                    mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                    t1 = 13                             // Mode 13: B1 Compositor Client!
                    mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                    movi @t1, 16384
                    mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                    a0 = sc.SYS_PROC_SPAWN
                    movi @a1, H_ROOT_JOB
                    movi @a2, H_CHECK_IMG
                    addr @a3, desc_buf
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = 'W'
                        invoke fail_step
                    end
                    addr @t0, m6_comp_pr
                    mem64[t0 + r_e * 8] = r0
                    r_e += 1
                end

                // Receive 64B PresentReq from BOTH client windows!
                r_e = 0
                while r_e <u 2 do
                .comp_rx:
                    addr @a2, m5_desc
                    addr @t0, m5_rx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 0
                    mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 64
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    addr @t0, m6_comp_ch
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_CHAN_RECV
                    invoke usys.u_syscall5
                    t1 = err.ERR_AGAIN
                    if r1 == t1 then
                        a0 = sc.SYS_THREAD_YIELD
                        invoke usys.u_syscall5
                        goto .comp_rx
                    end
                    addr @t0, m5_rx_buf
                    t1 = mem64[t0 + devt.PresentReq.present_id]
                    if t1 ~= 77 then
                        a0 = 'W'
                        invoke fail_step
                    end
                    r_e += 1
                end

                // Composite & present to hardware Display BEFORE releasing either client's buffer!
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r0 ~= 2 then
                    a0 = 'W'
                    invoke fail_step
                end

                // Now reply PresentationFeedback (32B) + BufferRelease (24B) to BOTH clients & wait clean exit!
                addr @t0, m5_tx_buf
                t1 = 0
                a0 = 0
                while a0 <u 64 do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = 77
                mem64[t0 + devt.PresentationFeedback.present_id] = t1
                t1 = devt.PF_STATUS_LATCHED
                mem32[t0 + devt.PresentationFeedback.status] = t1:32
                t0 += 32
                t1 = 77
                mem64[t0 + devt.BufferRelease.present_id] = t1
                t1 = 1
                mem64[t0 + devt.BufferRelease.backing_id] = t1

                r_e = 0
                while r_e <u 2 do
                    addr @a2, m5_desc
                    addr @t0, m5_tx_buf
                    mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                    t1 = 56
                    mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    t1 = 0
                    mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                    addr @t0, m6_comp_ch
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_CHAN_SEND
                    invoke usys.u_syscall5

                    addr @t0, m6_comp_pr
                    a0 = mem64[t0 + r_e * 8]
                    addr @a1, frec1_buf
                    invoke wait_proc_done
                    addr @t0, frec1_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                    if t1:32 ~= 0 then
                        a0 = 'W'
                        invoke fail_step
                    end
                    addr @t0, m6_comp_ch
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                    addr @t0, m6_comp_pr
                    a1 = mem64[t0 + r_e * 8]
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                    r_e += 1
                end

                // Verify DisplayLease revoke invalidates leased disp_h -> ERR_DEVICE_LOST!
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_DEV_LEASE_REVOKE
                a1 := r_a
                a2 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := r_d
                addr @a2, m6_io_sq
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_d
                addr @a2, m5_ev_buf
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                addr @t0, m5_ev_buf
                t1:32 = mem32[t0 + ipc.PortEvent.status]
                a0 = err.ERR_DEVICE_LOST
                if t1:32 ~= a0:32 then
                    a0 = 'W'
                    invoke fail_step
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_a
                invoke usys.u_syscall5
                addr @a0, msg_m6_6
                invoke log_cstr

                // -------------------------------------------------------------
                // M6 TEST 7/7: B5 Permanent Wedge Quarantine on proc_kill!
                // -------------------------------------------------------------
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                r_d := r0                               // blk_h -> granted to Mode 12 in Slot 5!

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 4
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_a = mem64[t0 + 0]                     // ctl_k
                r_b = mem64[t0 + 8]                     // ctl_c -> moved to child Slot 4!

                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_b
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_d
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // dup (overseer keeps r_d to arm FI_WEDGE)
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 12                                 // Mode 12: B5 permanent wedge child!
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end
                r_c := r0                               // child_h

                // Wait for child's "rdy" msg (means DmaBuf is pinned & FI_WEDGE=2 is armed!)
            .b5_wait_rdy:
                addr @a2, m5_desc
                addr @t0, m5_rx_buf
                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                t1 = 0
                mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                t1 = 64
                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem32[a2 + ipc.ChanMsgDesc.handles_len] = t1:32
                a0 = sc.SYS_CHAN_RECV
                a1 := r_a
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .b5_wait_rdy
                end

                // PID 1 (overseer) arms permanent B5 wedge (mode = 2) on BLK before killing child!
                a0 = sc.SYS_DEV_CONTROL
                a1 := r_d
                a2 = devt.DEV_OP_FI_WEDGE
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end

                // Kill child -> triggers dev_on_proc_teardown -> offlines BLK & quarantines 2 PFNs!
                a0 = sc.SYS_PROC_KILL
                a1 := r_c
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end

                // Verify subsequent dev_open(DEV_KIND_BLK) returns ERR_DEVICE_LOST!
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_DEVICE_LOST
                if r1 ~= t1 then
                    a0 = '3'
                    invoke fail_step
                end

                addr @a0, msg_m6_7
                invoke log_cstr
                addr @a0, msg_m6_all
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // run_m6_net_guest_a() — Guest A (10.0.2.1): Supervises netd, verifies
    //   Round-Trip #1, proc_kills netd -> verifies STREAM_ABORT ERR_PEER_CLOSED,
    //   respawns fresh netd & verifies Round-Trip #2!
    // =========================================================================
    align 4
    run_m6_net_guest_a:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // Open VirtIO-Net device
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_NET
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end
                r_a := r0                               // net_h

                // --- Instance #1 of netd ---
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // app_end1
                r_c = mem64[t0 + 8]                     // netd_end1 -> GRANT_MOVE to Slot 4!

                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_a
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0                                  // dup net_h so overseer keeps it for respawn!
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 1                                  // netd role = 1 (Guest A Server!)
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG                   // Slot 3 = netd.gex in mode >= 4!
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end
                r_d := r0                               // netd1_h

                // Wait for Round-Trip #1 payload ("GROUDON-NETD-1!") forwarded over ByteStream!
            .na_wait1:
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .na_wait1
                end
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end
                addr @t0, m5_rx_buf
                t1 = mem8[t0 + 13]                      // '1' in "GROUDON-NETD-1!"
                if t1 ~= '1' then
                    a0 = 'N'
                    invoke fail_step
                end
                addr @a0, msg_neta_1
                invoke log_cstr

                // Wait 40 ms so netd1 finishes echoing RT1 reply back to Guest B, then KILL netd1!
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                invoke usys.u_syscall5
                r_e := r0                               // timer port
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                movi @t0, 40000000
                a2 = r0
                a2 += t0
                a0 = sc.SYS_PORT_TIMER
                a1 := r_e
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_e
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PROC_KILL
                a1 := r_d
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'N'
                    invoke fail_step
                end

                // Verify abrupt kill caused STREAM_ABORT -> immediate ERR_PEER_CLOSED on app_end1!
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_PEER_CLOSED
                if r1 ~= t1 then
                    a0 = 'A'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_b
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_neta_2
                invoke log_cstr

                // --- Instance #2 of netd (Clean Restart!) ---
                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                     // app_end2
                r_c = mem64[t0 + 8]                     // netd_end2 -> GRANT_MOVE to Slot 4!

                addr @t0, grants_buf
                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_c

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'R'
                    invoke fail_step
                end
                r_d := r0                               // netd2_h

                // Wait for Round-Trip #2 payload ("GROUDON-NETD-2!") from Guest B via restarted netd!
            .na_wait2:
                a0 = sc.SYS_STREAM_READ
                a1 := r_b
                addr @a2, m5_rx_buf
                a3 = 64
                invoke usys.u_syscall5
                t1 = err.ERR_AGAIN
                if r1 == t1 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .na_wait2
                end
                addr @t0, m5_rx_buf
                t1 = mem8[t0 + 13]                      // '2' in "GROUDON-NETD-2!"
                if t1 ~= '2' then
                    a0 = 'R'
                    invoke fail_step
                end

                // Wait 80 ms so netd2 finishes echoing RT2 reply back to Guest B before exiting!
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                movi @t0, 80000000
                a2 = r0
                a2 += t0
                a0 = sc.SYS_PORT_TIMER
                a1 := r_e
                a3 = 2
                a4 = 0
                invoke usys.u_syscall5
                a0 = sc.SYS_PORT_WAIT
                a1 := r_e
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PROC_KILL
                a1 := r_d
                invoke usys.u_syscall5
                addr @a0, msg_neta_3
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // run_m6_net_guest_b() — Guest B (10.0.2.2): Spawns client netd & verifies
    //   ARP + Round-Trip #1 (UDP) + Round-Trip #2 (TCP post-restart)!
    // =========================================================================
    align 4
    run_m6_net_guest_b:
        do
            let r_a @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_NET
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'B'
                    invoke fail_step
                end
                r_a := r0

                a0 = sc.SYS_STREAM_CREATE
                movi @a1, H_ROOT_JOB
                a2 = typ.PAGE_SIZE
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]
                r_c = mem64[t0 + 8]

                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_a
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.flags] = t1:32
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 2                                  // netd role = 2 (Guest B Client!)
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 16384
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                movi @a1, H_ROOT_JOB
                movi @a2, H_CHECK_IMG
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = 'B'
                    invoke fail_step
                end
                r_d := r0

                a0 := r_d
                addr @a1, frec1_buf
                invoke wait_proc_done
                addr @t0, frec1_buf
                t1:32 = mem32[t0 + tt.FaultRecord.reason]
                if t1:32 ~= tt.FAULT_NONE then
                    a0 = 'B'
                    invoke fail_step
                end
                t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                if t1:32 ~= 0 then
                    a0 = 'B'
                    invoke fail_step
                end
                addr @a0, msg_netb_ok
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // M7 Helpers: TOCTOU Mutator Thread + M7 SPSC Port Ring Suite & 2x Bench
    // =========================================================================

    // m7_mutator_thread(arg0=sq_va) — runs on sibling CPU (-smp 4), rapidly mutating
    // SQ entry slots [0..31] concurrently with kernel SQ doorbell snapshots!
    align 4
    m7_mutator_thread:
        do
            let sqva @ abi.s0, k @ abi.s1
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            sqva = a0
            k = 0
        .mut_loop:
            addr @t0, m7_stop
            t1 = mem64[t0]
            if t1 ~= 0 then
                addr @t0, m7_done
                t1 = 1
                mem64[t0] = t1
                a0 = sc.SYS_THREAD_EXIT
                invoke usys.u_syscall5
            end
            // Flip slot (k & 31) opcode/target/len between valid & invalid values!
            t0 = k
            t0 &= 31
            t0 <<= 6
            t0 += ipc.PortRingHeader.SIZE
            t0 += sqva
            t1 = k
            t1 &= 1
            if t1 == 0 then
                t1 = 0xDEAD
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                t1 = 99
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                movi @t1, 0x12345678
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
            else
                addr @t1, m7_blk_h
                t1 = mem64[t1]
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                t1 = ipc.IO_OP_READ
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 512
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
            end
            k += 1
            goto .mut_loop
        end

    // helper: m7_fill_read_ent(arg0=dst_64b, arg1=lba_bytes, arg2=req_id)
    align 4
    m7_fill_read_ent:
        do
            let dst @ abi.arg0, off @ abi.arg1, rid @ abi.arg2, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            t1 = 0
            while t0 <u 64 do
                mem64[dst + t0] = t1
                t0 += 8
            end
            mem64[dst + ipc.IoSubmitEntry.user_key] = rid
            addr @t0, m7_blk_h
            t0 = mem64[t0]
            mem64[dst + ipc.IoSubmitEntry.target] = t0
            addr @t0, m7_dma_h
            t0 = mem64[t0]
            mem64[dst + ipc.IoSubmitEntry.buf_handle] = t0
            t0 = ipc.IO_OP_READ
            mem16[dst + ipc.IoSubmitEntry.opcode] = t0
            mem64[dst + ipc.IoSubmitEntry.target_off] = off
            t0 = 512
            mem64[dst + ipc.IoSubmitEntry.len] = t0
            mem64[dst + ipc.IoSubmitEntry.req_id] = rid
            ret
        end

    // run_m7_suite() — M7 SPSC Port Rings (0x36), Hardening, TOCTOU Torture & 2x Microbench!
    align 4
    run_m7_suite:
        do
            let pt_h @ abi.s0, sq_va @ abi.s1, cq_va @ abi.s2, r_c @ abi.s3, r_d @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // =============================================================
                // M7 TEST 1: Hardened port_ring_attach & Single Active Drain Mode
                // =============================================================
                // Allocate 2x 4 KiB VmObjs (SQ & CQ) and map RW
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                addr @t0, m7_sq_vmo
                mem64[t0] = r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                addr @t0, m7_cq_vmo
                mem64[t0] = r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                sq_va := r0
                addr @t0, m7_sq_va
                mem64[t0] = sq_va

                movi @a0, H_SELF_SPACE
                a1 = 0
                addr @t0, m7_cq_vmo
                a2 = mem64[t0]
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                cq_va := r0
                addr @t0, m7_cq_va
                mem64[t0] = cq_va

                // Negative 1: wrong Port capacity (cap=16 != 32) -> ERR_INVAL
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := r_c
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5

                // Create cap=32 Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = ipc.PORT_RING_CAP
                a3 = 0
                invoke usys.u_syscall5
                pt_h := r0

                // Negative 2: sq == cq -> ERR_INVAL
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                a3 := a2
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 3: non-zero flags -> ERR_INVAL
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 1
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Positive attach!
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '1'
                    invoke fail_step
                end

                // Verify PortRingHeader magic ("PRNG"), version=1, entry_size=64, ring_mask=31
                t0:32 = mem32[sq_va + ipc.PortRingHeader.magic]
                movi @t1, ipc.PORT_RING_MAGIC
                if t0:32 ~= t1:32 then
                    a0 = '1'
                    invoke fail_step
                end
                t0:32 = mem32[cq_va + ipc.PortRingHeader.ring_mask]
                if t0:32 ~= ipc.PORT_RING_MASK then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 4: re-attach -> ERR_BUSY
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 5: vmobj_seal_exec on attached ring VmObj -> ERR_BUSY!
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                addr @t0, m7_sq_vmo
                a1 = mem64[t0]
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 6: Single Active Drain Mode — port_wait with non-zero out_ptr -> ERR_BUSY!
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_BUSY
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Negative 7: port_wait(pt_h, 0, 1, 0) -> ERR_INVAL!
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end

                // Positive 8: port_wait(pt_h, 0, 0, now + 2 ms) -> ERR_TIMED_OUT!
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                movi @t0, 2000000
                a4 = r0
                a4 += t0
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_TIMED_OUT
                if r1 ~= t1 then
                    a0 = '1'
                    invoke fail_step
                end
                addr @a0, msg_m7_1
                invoke log_cstr

                // =============================================================
                // M7 TEST 2: Monotonic Index Security & Mid-Batch Tail Safety
                // =============================================================
                // Open VirtIO-Blk & create 4 KiB DmaBuf
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m7_blk_h
                mem64[t0] = r0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0
                a0 = sc.SYS_DMABUF_CREATE
                a1 := r_c
                a2 = 0
                movi @a3, typ.PAGE_SIZE
                a4 = devt.DMA_DIR_BIDIR
                addr @t0, m7_blk_h
                a5 = mem64[t0]
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                addr @t0, m7_dma_h
                mem64[t0] = r0

                // Corrupt sq.head backward (0xFFFFFFFF) -> ERR_INVAL!
                movi @t0, 0xffffffff
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end

                // Corrupt sq.head > cap (33) -> ERR_INVAL!
                t0 = 33
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end

                // Mid-batch failure: 4 entries where #0,#1 valid, #2 bad target, #3 valid!
                a0 = sq_va
                a0 += 128
                a1 = 0
                a2 = 10
                invoke m7_fill_read_ent
                a0 = sq_va
                a0 += 192
                a1 = 512
                a2 = 11
                invoke m7_fill_read_ent
                a0 = sq_va
                a0 += 256
                a1 = 1024
                a2 = 12
                invoke m7_fill_read_ent
                // Sabotage entry #2 target handle!
                a0 = sq_va
                a0 += 256
                movi @t0, 0xDEAD
                mem64[a0 + ipc.IoSubmitEntry.target] = t0
                a0 = sq_va
                a0 += 320
                a1 = 1536
                a2 = 13
                invoke m7_fill_read_ent

                if_arch aarch64
                    dmb ishst
                elseif_arch x86
                    sfence
                end
                t0 = 4
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                // MUST return (2, OK), sq.tail == 2 (entry #2 NOT dropped!), cq.head == 2!
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[sq_va + ipc.PortRingHeader.tail]
                if t0:32 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                if t0:32 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end

                // port_wait(pt_h, 0, 0, 0) -> returns (2, OK) without copying!
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end

                // Corrupt cq.tail backward (0xFFFFFFFF) & ahead of head (3) -> ERR_INVAL!
                movi @t0, 0xffffffff
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end
                t0 = 3
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                t1 = err.ERR_INVAL
                if r1 ~= t1 then
                    a0 = '2'
                    invoke fail_step
                end

                // Consume 2 CQ events, repair entry #2, kick again -> completes #2 and #3!
                t0 = 2
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                a0 = sq_va
                a0 += 256
                a1 = 1024
                a2 = 12
                invoke m7_fill_read_ent
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '2'
                    invoke fail_step
                end
                if r0 ~= 2 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[sq_va + ipc.PortRingHeader.tail]
                if t0:32 ~= 4 then
                    a0 = '2'
                    invoke fail_step
                end
                t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                if t0:32 ~= 4 then
                    a0 = '2'
                    invoke fail_step
                end
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                addr @a0, msg_m7_2
                invoke log_cstr

                // =============================================================
                // M7 TEST 3: SMP TOCTOU Mutator Thread Torture (-smp 4)
                // =============================================================
                addr @t0, m7_stop
                t1 = 0
                mem64[t0] = t1
                addr @t0, m7_done
                mem64[t0] = t1

                a0 = sc.SYS_THREAD_CREATE
                movi @a1, H_SELF_PROC
                addr @a2, m7_mutator_thread
                addr @a3, m7_mut_stk
                movi @t0, 4080
                a3 += t0
                a4 := sq_va
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '3'
                    invoke fail_step
                end

                // Hammer 128 SQ doorbell kicks while sibling CPU mutates SQ entries!
                r_c = 0
                r_d = 4                                 // current sq.head
                while r_c <u 128 do
                    // Fill slot (r_d & 31) with valid READ, advance head by 1, kick doorbell
                    t0 = r_d
                    t0 &= 31
                    t0 <<= 6
                    t0 += ipc.PortRingHeader.SIZE
                    a0 = sq_va
                    a0 += t0
                    a1 = 0
                    a2 = 100
                    a2 += r_c
                    invoke m7_fill_read_ent
                    // Only advance sq.head if previous entry was consumed (sq.tail == r_d)
                    t0:32 = mem32[sq_va + ipc.PortRingHeader.tail]
                    if t0:32 == r_d:32 then
                        r_d += 1
                        if_arch aarch64
                            dmb ishst
                        elseif_arch x86
                            sfence
                        end
                        mem32[sq_va + ipc.PortRingHeader.head] = r_d:32
                    end
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := pt_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    invoke usys.u_syscall5
                    // Drain any completed CQ events cleanly
                    t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                    mem32[cq_va + ipc.PortRingHeader.tail] = t0:32
                    r_c += 1
                end

                // Stop mutator thread & wait for clean exit
                addr @t0, m7_stop
                t1 = 1
                mem64[t0] = t1
            .wait_mut:
                addr @t0, m7_done
                t1 = mem64[t0]
                if t1 == 0 then
                    a0 = sc.SYS_THREAD_YIELD
                    invoke usys.u_syscall5
                    goto .wait_mut
                end
                addr @a0, msg_m7_3
                invoke log_cstr

                // =============================================================
                // M7 TEST 4: Clean Port Teardown/Re-Attach + 2x Throughput Benchmark!
                // =============================================================
                // Close pt_h -> verifies OBJ_PORT ref_count==0 unpins VMO_F_RING_PINNED!
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := pt_h
                invoke usys.u_syscall5

                // Create fresh cap=32 ring Port + baseline copy-mode Port
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = ipc.PORT_RING_CAP
                a3 = 0
                invoke usys.u_syscall5
                pt_h := r0                              // ring port
                a0 = sc.SYS_PORT_RING_ATTACH
                a1 := pt_h
                addr @t0, m7_sq_vmo
                a2 = mem64[t0]
                addr @t0, m7_cq_vmo
                a3 = mem64[t0]
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = '4'
                    invoke fail_step
                end

                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = ipc.PORT_RING_CAP
                a3 = 0
                invoke usys.u_syscall5
                r_c := r0                               // baseline copy-mode port

                // Warmup both paths (16 ops each)
                r_d = 0
                while r_d <u 16 do
                    addr @a0, m7_sq_ent
                    a1 = 0
                    a2 = 1
                    invoke m7_fill_read_ent
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := r_c
                    addr @a2, m7_sq_ent
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    a0 = sc.SYS_PORT_WAIT
                    a1 := r_c
                    addr @a2, m5_ev_buf
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    r_d += 1
                end
                r_d = 0
                while r_d <u 16 do
                    t0 = r_d
                    t0 <<= 6
                    t0 += ipc.PortRingHeader.SIZE
                    a0 = sq_va
                    a0 += t0
                    a1 = 0
                    a2 = 1
                    a2 += r_d
                    invoke m7_fill_read_ent
                    r_d += 1
                end
                t0 = 16
                mem32[sq_va + ipc.PortRingHeader.head] = t0:32
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                a1 := pt_h
                a2 = 0
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                mem32[cq_va + ipc.PortRingHeader.tail] = t0:32

                // Alternating A / B / A / B benchmark: 2 rounds x 128 ops = 256 completed, drained ops each!
                addr @t0, m7_base_ns
                t1 = 0
                mem64[t0] = t1
                addr @t0, m7_ring_ns
                mem64[t0] = t1

                // Track ring cursor in m7_stop (reused temp: starts at 16!)
                addr @t0, m7_stop
                t1 = 16
                mem64[t0] = t1

                // 2 alternating rounds (round stored in m7_done)
                addr @t0, m7_done
                t1 = 0
                mem64[t0] = t1
            .bench_round:
                addr @t0, m7_done
                t1 = mem64[t0]
                if t1 >=u 2 then
                    goto .bench_check
                end

                // --- Path A: Baseline port_submit_batch + port_wait (128 ops) ---
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                mem64[t0] = r0                          // t_start
                r_d = 0
                while r_d <u 128 do
                    addr @a0, m7_sq_ent
                    a1 = 0
                    a2 = 1
                    a2 += r_d
                    invoke m7_fill_read_ent
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := r_c
                    addr @a2, m7_sq_ent
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 1 then
                        a0 = '4'
                        invoke fail_step
                    end
                    a0 = sc.SYS_PORT_WAIT
                    a1 := r_c
                    addr @a2, m5_ev_buf
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 1 then
                        a0 = '4'
                        invoke fail_step
                    end
                    r_d += 1
                end
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                t1 = mem64[t0]
                r0 -= t1
                addr @t0, m7_base_ns
                t1 = mem64[t0]
                t1 += r0
                mem64[t0] = t1

                // --- Path B: Mapped SPSC Ring (8 x 16-op batches = 128 ops, 0 port_wait syscalls!) ---
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                mem64[t0] = r0
                r_d = 0
                while r_d <u 8 do
                    addr @t0, m7_stop
                    a4 = mem64[t0]                      // cur ring head
                    a5 = 0
                    while a5 <u 16 do
                        t0 = a4
                        t0 += a5
                        t0 &= 31
                        t0 <<= 6
                        t0 += ipc.PortRingHeader.SIZE
                        a0 = sq_va
                        a0 += t0
                        a1 = 0
                        a2 = 1
                        a2 += a5
                        invoke m7_fill_read_ent
                        a5 += 1
                    end
                    a4 += 16
                    addr @t0, m7_stop
                    mem64[t0] = a4
                    if_arch aarch64
                        dmb ishst
                    elseif_arch x86
                        sfence
                    end
                    mem32[sq_va + ipc.PortRingHeader.head] = a4:32
                    a0 = sc.SYS_PORT_SUBMIT_BATCH
                    a1 := pt_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    invoke usys.u_syscall5
                    if r0 ~= 16 then
                        a0 = '4'
                        invoke fail_step
                    end
                    // Zero-syscall mapped CQ drain & status verification!
                    if_arch aarch64
                        dmb ishld
                    elseif_arch x86
                        lfence
                    end
                    addr @t0, m7_stop
                    a4 = mem64[t0]
                    t0:32 = mem32[cq_va + ipc.PortRingHeader.head]
                    if t0:32 ~= a4:32 then
                        a0 = '4'
                        invoke fail_step
                    end
                    // Verify all 16 CQ slots had status == OK & result0 == 512
                    a5 = a4
                    a5 -= 16
                    while a5 <u a4 do
                        t0 = a5
                        t0 &= 31
                        t0 <<= 6
                        t0 += ipc.PortRingHeader.SIZE
                        t0 += cq_va
                        t1:32 = mem32[t0 + ipc.PortEvent.status]
                        if t1:32 ~= 0 then
                            a0 = '4'
                            invoke fail_step
                        end
                        t1 = mem64[t0 + ipc.PortEvent.result0]
                        if t1 ~= 512 then
                            a0 = '4'
                            invoke fail_step
                        end
                        a5 += 1
                    end
                    if_arch aarch64
                        dmb ish
                    elseif_arch x86
                        sfence
                    end
                    mem32[cq_va + ipc.PortRingHeader.tail] = a4:32
                    r_d += 1
                end
                a0 = sc.SYS_CLOCK_MONOTONIC
                invoke usys.u_syscall5
                addr @t0, m6_gfs_pt
                t1 = mem64[t0]
                r0 -= t1
                addr @t0, m7_ring_ns
                t1 = mem64[t0]
                t1 += r0
                mem64[t0] = t1

                addr @t0, m7_done
                t1 = mem64[t0]
                t1 += 1
                mem64[t0] = t1
                goto .bench_round

            .bench_check:
                // Assert >= 2x ops/sec throughput (base_ns >= 2 * ring_ns)!
                addr @t0, m7_base_ns
                a0 = mem64[t0]
                addr @t0, m7_ring_ns
                a1 = mem64[t0]
                if a1 == 0 then
                    a0 = '4'
                    invoke fail_step
                end
                a1 <<= 1                                // 2 * ring_ns
                if a0 <u a1 then
                    a0 = 'B'
                    invoke fail_step
                end

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := r_c
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := pt_h
                invoke usys.u_syscall5

                addr @a0, msg_m7_4
                invoke log_cstr
                addr @a0, msg_m7_all
                invoke log_cstr
            end
            ret
        end

    // =========================================================================
    // PID 1 Bare-Metal Supervisor (entry_arg == 0; Spec 12)
    // Single-Port event loop: supervises netd + isolated agent + shell cohort,
    // serves exact control verbs over ChannelEnd (status, ask rng, spawn <name>, power off/halt),
    // inspects FaultRecord on crash and auto-respawns!
    // =========================================================================
    align 4
    overseer_send_reply:
        // arg0 = cstr_ptr, arg1 = optional handle to GRANT_MOVE (0 = none),
        // arg2 = optional rights_mask (0 -> typ.RIGHT_ALL)
        // returns ret0 = send_err (err.OK on success; caller cleans up opt handle on failure!)
        do
            let s @ abi.s0, gh @ abi.s1, rmask @ abi.s2, n @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                s = a0
                gh = a1
                rmask = a2
                if rmask == 0 then
                    movi @rmask, typ.RIGHT_ALL
                end
                n = 0
                while n <u 120 do
                    t0 = mem8[s + n]
                    if t0 == 0 then
                        break
                    end
                    n += 1
                end
                addr @t0, k_chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = s
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = n:32
                t1 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32
                if gh ~= 0 then
                    addr @a2, k_gr_one
                    mem64[a2 + st.HandleGrant.src_handle] = gh
                    mem32[a2 + st.HandleGrant.dst_slot] = t1:32
                    mem32[a2 + st.HandleGrant.rights_mask] = rmask:32
                    t1 = st.GRANT_MOVE
                    mem32[a2 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[a2 + st.HandleGrant.pad] = t1:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a2
                    t1 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                else
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                end
                a0 = sc.SYS_CHAN_SEND
                addr @t1, k_ctl_h
                a1 = mem64[t1]
                addr @a2, k_chan_desc
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // overseer_load_initrd_gex(arg0=name_cstr) -> ret0=sealed_vmo_h (0 if not found)
    // Maps Slot 5 RO initrd archive, parses GRD1 table, carves & seals a VmObj for the named GEX binary!
    align 4
    overseer_load_initrd_gex:
        do
            let nm @ abi.s0, iva @ abi.s1, doff @ abi.s2, dsz @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, dst_va: u64), align 16
                nm = a0
                vmo_h = 0

                // 1. Lazily map Slot 5 (H_INITRD) read-only into overseer's VmSpace!
                addr @t0, k_initrd_va
                iva = mem64[t0]
                if iva == 0 then
                    movi @a0, H_SELF_SPACE
                    a1 = 0
                    movi @a2, H_INITRD
                    a3 = 0
                    movi @a4, typ.PAGE_SIZE
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .done
                    end
                    iva := r0
                    // Check GRD1 magic (0x31445247) & total_bytes (+16)
                    t0:32 = mem32[iva + 0]
                    movi @t1, 0x31445247
                    if t0:32 ~= t1:32 then
                        goto .done
                    end
                    dsz = mem64[iva + 16]               // total_bytes (4 KiB aligned)
                    // Unmap page 0 & remap full archive RO!
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 := iva
                    movi @a3, typ.PAGE_SIZE
                    invoke usys.u_syscall5
                    movi @a0, H_SELF_SPACE
                    a1 = 0
                    movi @a2, H_INITRD
                    a3 = 0
                    a4 := dsz
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .done
                    end
                    iva := r0
                    addr @t0, k_initrd_va
                    mem64[t0] = iva
                end

                // 2. Scan Grd1Entry[0..entry_count) (48B each starting at iva + 32)
                a0:32 = mem32[iva + 8]                  // entry_count
                a1 = 0
                while a1 <u a0 do
                    a2 = a1
                    a3 = 48
                    a2 *= a3
                    a2 += 32
                    a2 += iva                           // &entry[a1]
                    a3 = 0
                    while a3 <u 32 do
                        t0 = mem8[a2 + a3]
                        t1 = mem8[nm + a3]
                        if t0 ~= t1 then
                            goto .next_ent
                        end
                        if t0 == 0 then
                            doff = mem64[a2 + 32]       // data_off
                            dsz = mem64[a2 + 40]        // data_size
                            goto .found_ent
                        end
                        a3 += 1
                    end
                .next_ent:
                    a1 += 1
                end
                goto .done

            .found_ent:
                // 3. Create page-rounded VmObj, map RW, copy payload, unmap, and seal RO+X!
                a2 = dsz
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                vmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 = mem64[stack + frame.psz]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                // Copy dsz bytes from iva + doff into dst_va
                a0 := r0
                a1 = iva
                a1 += doff
                a2 = 0
                while a2 <u dsz do
                    t0 = mem8[a1 + a2]
                    mem8[a0 + a2] = t0
                    a2 += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.psz]
                invoke usys.u_syscall5

                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := vmo_h
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                end
            .done:
                r0 := vmo_h
            end
            ret
        end

    // overseer_load_gfs_gex(arg0=rel_ptr, arg1=rel_len) -> ret0=sealed_exec_vmo_h (0 on error)
    // Loads a disk-backed GEX1 binary from GFS (e.g. "bin/hello.gex") WITHOUT ever granting EXEC on
    // VMO_KIND_FILE_RO: maps file VMO RO, validates GEX1 header & file_bytes (64..262144 B), copies into
    // a fresh anonymous VmObj, unmaps both, closes file/fvmo, and calls SYS_VMOBJ_SEAL_EXEC.
    // Guarantees zero leaked handles or VM mappings on EVERY success and error exit path!
    align 4
    overseer_load_gfs_gex:
        do
            let rel_p @ abi.s0, rel_l @ abi.s1, fh @ abi.s2, fvmo_h @ abi.s3, exec_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fsize: u64, map_len: u64, src_va: u64, dst_va: u64, fbytes: u64), align 16
                rel_p = a0
                rel_l = a1
                fh = 0
                fvmo_h = 0
                exec_h = 0
                t0 = 0
                mem64[stack + frame.map_len] = t0
                mem64[stack + frame.src_va] = t0
                mem64[stack + frame.dst_va] = t0

                addr @t0, k_gfs_root_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .fail
                end

                // 1. Open file on GFS root DirHandle (READ | INSPECT only)
                a0 = sc.SYS_FILE_OPEN
                a2 := rel_p
                a3 := rel_l
                a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                fh := r0

                // 2. Stat file & enforce [64 .. GFS_FILE_VMO_MAX_PAGES * 4096] (~1.97 MiB) byte bounds
                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, k_gfs_stat_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, k_gfs_stat_buf
                t1 = mem64[t0 + devt.FileStat.size_bytes]
                if t1 <u gex_abi.GexHeader.SIZE then
                    goto .fail
                end
                movi @t0, devt.GFS_FILE_VMO_MAX_PAGES * typ.PAGE_SIZE
                if t1 >u t0 then
                    goto .fail
                end
                mem64[stack + frame.fsize] = t1

                // Compute page-aligned mapping size
                a4 = t1
                movi @t0, typ.PAGE_OFFSET_MASK
                a4 += t0
                movi @t0, typ.PAGE_MASK
                a4 &= t0
                mem64[stack + frame.map_len] = a4

                // 3. Snapshot file into strictly NX VMO_KIND_FILE_RO & map RO
                a0 = sc.SYS_FILE_AS_VMO
                a1 := fh
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                fvmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo_h
                a3 = 0
                a4 = mem64[stack + frame.map_len]
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.src_va] = r0

                // 4. Pre-check GEX1 magic & logical file_bytes <= fsize
                t0:32 = mem32[r0 + gex_abi.GexHeader.magic]
                movi @t1, gex_abi.GEX_MAGIC
                if t0:32 ~= t1:32 then
                    goto .fail
                end
                t0 = mem64[r0 + gex_abi.GexHeader.file_bytes]
                if t0 <u gex_abi.GexHeader.SIZE then
                    goto .fail
                end
                t1 = mem64[stack + frame.fsize]
                if t0 >u t1 then
                    goto .fail
                end
                mem64[stack + frame.fbytes] = t0

                // 5. Allocate fresh anonymous VMO in H_ROOT_JOB, map RW, copy file_bytes!
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a2 = mem64[stack + frame.map_len]
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                exec_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := exec_h
                a3 = 0
                a4 = mem64[stack + frame.map_len]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.dst_va] = r0

                // Copy fbytes from src_va -> dst_va (8-byte words + tail bytes)
                a0 := r0
                a1 = mem64[stack + frame.src_va]
                a2 = mem64[stack + frame.fbytes]
                a3 = 0
                t1 = a2
                t1 &= ~7
                while a3 <u t1 do
                    t0 = mem64[a1 + a3]
                    mem64[a0 + a3] = t0
                    a3 += 8
                end
                while a3 <u a2 do
                    t0 = mem8[a1 + a3]
                    mem8[a0 + a3] = t0
                    a3 += 1
                end

                // 6. Unmap BOTH mappings & close file/fvmo BEFORE sealing exec_h!
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.map_len]
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.dst_va] = t0

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.src_va]
                a3 = mem64[stack + frame.map_len]
                invoke usys.u_syscall5
                t0 = 0
                mem64[stack + frame.src_va] = t0

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := fvmo_h
                invoke usys.u_syscall5
                fvmo_h = 0

                a0 = sc.SYS_HANDLE_CLOSE
                a1 := fh
                invoke usys.u_syscall5
                fh = 0

                // 7. Seal anonymous VMO W^X -> RO+X!
                a0 = sc.SYS_VMOBJ_SEAL_EXEC
                a1 := exec_h
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 := exec_h
                goto .done

            .fail:
                a2 = mem64[stack + frame.dst_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 = mem64[stack + frame.map_len]
                    invoke usys.u_syscall5
                end
                a2 = mem64[stack + frame.src_va]
                if a2 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a3 = mem64[stack + frame.map_len]
                    invoke usys.u_syscall5
                end
                if fvmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fvmo_h
                    invoke usys.u_syscall5
                end
                if fh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    invoke usys.u_syscall5
                end
                if exec_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := exec_h
                    invoke usys.u_syscall5
                end
                r0 = 0
            .done:
            end
            ret
        end

    // overseer_load_initrd_data_vmo(arg0=name_cstr) -> ret0=data_vmo_h (0 if not found)
    // Carves a named data file (e.g. "startup.lua") from Slot 5 RO initrd (GRD1) into a
    // page-aligned NX data VmObj (does NOT call SEAL_EXEC).
    // Data VMO layout (zero-ambiguity exact length header):
    //   [0x00..0x08)            = u64 byte_len (exact payload length in bytes)
    //   [0x08..0x08 + byte_len) = raw file bytes (trailing bytes zero-filled)
    align 4
    overseer_load_initrd_data_vmo:
        do
            let nm @ abi.s0, iva @ abi.s1, doff @ abi.s2, dsz @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, dst_va: u64), align 16
                nm = a0
                vmo_h = 0

                // 1. Lazily map Slot 5 (H_INITRD) read-only into overseer's VmSpace if not yet mapped
                addr @t0, k_initrd_va
                iva = mem64[t0]
                if iva == 0 then
                    movi @a0, H_SELF_SPACE
                    a1 = 0
                    movi @a2, H_INITRD
                    a3 = 0
                    movi @a4, typ.PAGE_SIZE
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .done
                    end
                    iva := r0
                    t0:32 = mem32[iva + 0]
                    movi @t1, 0x31445247
                    if t0:32 ~= t1:32 then
                        goto .done
                    end
                    dsz = mem64[iva + 16]
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 := iva
                    movi @a3, typ.PAGE_SIZE
                    invoke usys.u_syscall5
                    movi @a0, H_SELF_SPACE
                    a1 = 0
                    movi @a2, H_INITRD
                    a3 = 0
                    a4 := dsz
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .done
                    end
                    iva := r0
                    addr @t0, k_initrd_va
                    mem64[t0] = iva
                end

                // 2. Scan Grd1Entry[0..entry_count) (48B each starting at iva + 32)
                a0:32 = mem32[iva + 8]
                a1 = 0
                while a1 <u a0 do
                    a2 = a1
                    a3 = 48
                    a2 *= a3
                    a2 += 32
                    a2 += iva
                    a3 = 0
                    while a3 <u 32 do
                        t0 = mem8[a2 + a3]
                        t1 = mem8[nm + a3]
                        if t0 ~= t1 then
                            goto .next_ent
                        end
                        if t0 == 0 then
                            doff = mem64[a2 + 32]
                            dsz = mem64[a2 + 40]
                            goto .found_ent
                        end
                        a3 += 1
                    end
                .next_ent:
                    a1 += 1
                end
                goto .done

            .found_ent:
                // 3. Create page_align(dsz + 8) VmObj, map RW, write [0..8)=dsz + [8..8+dsz)=data, unmap (NX!)
                a2 = dsz
                a2 += 8
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                vmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 = mem64[stack + frame.psz]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                    goto .done
                end
                mem64[stack + frame.dst_va] = r0

                a0 = mem64[stack + frame.dst_va]
                mem64[a0 + 0] = dsz
                a0 += 8
                a1 = iva
                a1 += doff
                a2 = 0
                a3 = dsz
                a3 &= (~7)
                while a2 <u a3 do
                    t0 = mem64[a1 + a2]
                    mem64[a0 + a2] = t0
                    a2 += 8
                end
                while a2 <u dsz do
                    t0 = mem8[a1 + a2]
                    mem8[a0 + a2] = t0
                    a2 += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 = mem64[stack + frame.dst_va]
                a3 = mem64[stack + frame.psz]
                invoke usys.u_syscall5
            .done:
                r0 := vmo_h
            end
            ret
        end

    // overseer_load_gfs_icon_pack() -> ret0=vmo_h (0 if diskless or /icons/00.gvp absent)
    // Reads immutable GFS shards /icons/00.gvp .. 07.gvp and assembles them into ONE read-only NX VmObj:
    //   [0x00..0x08) = u64 total_bytes
    //   [0x08..0x08 + total_bytes) = full unified WhiteSur + McMojave GVP1 pack!
    align 4
    overseer_load_gfs_icon_pack:
        do
            let sh_i @ abi.s0, nshd @ abi.s1, tot @ abi.s2, pack_h @ abi.s3, dst_va @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(psz: u64, cur_off: u64, fh: u64, svmo: u64, sva: u64, smap: u64, slen: u64), align 16
                pack_h = 0
                addr @t0, k_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                // Seed k_shd_path = "icons/00.gvp"
                addr @a0, str_icon_shd
                addr @a1, k_shd_path
                t0 = 0
                while t0 <u 13 do
                    t1 = mem8[a0 + t0]
                    mem8[a1 + t0] = t1
                    t0 += 1
                end

                // Pass 1: Stat shards 00..31 to compute total pack bytes
                sh_i = 0
                nshd = 0
                tot = 0
                while sh_i <u 32 do
                    addr @a2, k_shd_path
                    t0 = 0
                    t1 := sh_i
                    while t1 >=u 10 do
                        t0 += 1
                        t1 -= 10
                    end
                    t0 += '0'
                    t1 += '0'
                    mem8[a2 + 6] = t0
                    mem8[a2 + 7] = t1
                    a0 = sc.SYS_FILE_OPEN
                    addr @t0, k_gfs_root_h
                    a1 = mem64[t0]
                    a3 = 12
                    a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    mem64[stack + frame.fh] = r0

                    a1 := r0
                    a0 = sc.SYS_FILE_STAT
                    addr @a2, k_gfs_stat_buf
                    invoke usys.u_syscall5
                    t0 := r1
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.fh]
                    invoke usys.u_syscall5
                    if t0 ~= err.OK then
                        break
                    end
                    addr @t0, k_gfs_stat_buf
                    t1 = mem64[t0 + devt.FileStat.size_bytes]
                    if t1 == 0 then
                        break
                    end
                    addr @t0, k_shd_sizes
                    mem64[t0 + sh_i * 8] = t1
                    tot += t1
                    nshd += 1
                    sh_i += 1
                end

                if nshd == 0 then
                    goto .done
                end
                movi @t0, 67108864                                  // <= 64 MiB icon pack VMO cap
                if tot >u t0 then
                    goto .done
                end

                // Create contiguous NX VmObj of page_align(tot + 8) and map RW
                a2 = tot
                a2 += 8
                movi @t0, typ.PAGE_OFFSET_MASK
                a2 += t0
                movi @t0, typ.PAGE_MASK
                a2 &= t0
                mem64[stack + frame.psz] = a2

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_ROOT_JOB
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                pack_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := pack_h
                a3 = 0
                a4 = mem64[stack + frame.psz]
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := pack_h
                    invoke usys.u_syscall5
                    pack_h = 0
                    goto .done
                end
                dst_va := r0
                mem64[dst_va + 0] = tot

                // Pass 2: Copy each shard into dst_va + 8 + cur_off via SYS_FILE_AS_VMO
                t0 = 0
                mem64[stack + frame.cur_off] = t0
                sh_i = 0
                while sh_i <u nshd do
                    addr @a2, k_shd_path
                    t0 = 0
                    t1 := sh_i
                    while t1 >=u 10 do
                        t0 += 1
                        t1 -= 10
                    end
                    t0 += '0'
                    t1 += '0'
                    mem8[a2 + 6] = t0
                    mem8[a2 + 7] = t1
                    a0 = sc.SYS_FILE_OPEN
                    addr @t0, k_gfs_root_h
                    a1 = mem64[t0]
                    a3 = 12
                    a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .unmap_fail
                    end
                    mem64[stack + frame.fh] = r0

                    a1 := r0
                    a0 = sc.SYS_FILE_AS_VMO
                    a2 = 0
                    invoke usys.u_syscall5
                    t0 := r1
                    mem64[stack + frame.svmo] = r0
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.fh]
                    invoke usys.u_syscall5
                    if t0 ~= err.OK then
                        goto .unmap_fail
                    end

                    addr @t0, k_shd_sizes
                    a4 = mem64[t0 + sh_i * 8]
                    mem64[stack + frame.slen] = a4
                    movi @t0, typ.PAGE_OFFSET_MASK
                    a4 += t0
                    movi @t0, typ.PAGE_MASK
                    a4 &= t0
                    mem64[stack + frame.smap] = a4

                    movi @a0, H_SELF_SPACE
                    a1 = 0
                    a2 = mem64[stack + frame.svmo]
                    a3 = 0
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 = mem64[stack + frame.svmo]
                        invoke usys.u_syscall5
                        goto .unmap_fail
                    end
                    mem64[stack + frame.sva] = r0

                    // Fast 8-byte copy
                    a1 := r0
                    a0 = dst_va
                    a0 += 8
                    t0 = mem64[stack + frame.cur_off]
                    a0 += t0
                    a3 = mem64[stack + frame.slen]
                    a2 = 0
                    a4 := a3
                    a4 &= (~7)
                    while a2 <u a4 do
                        t0 = mem64[a1 + a2]
                        mem64[a0 + a2] = t0
                        a2 += 8
                    end
                    while a2 <u a3 do
                        t0 = mem8[a1 + a2]
                        mem8[a0 + a2] = t0
                        a2 += 1
                    end
                    t0 = mem64[stack + frame.cur_off]
                    t0 += a3
                    mem64[stack + frame.cur_off] = t0

                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, H_SELF_SPACE
                    a2 = mem64[stack + frame.sva]
                    a3 = mem64[stack + frame.smap]
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.svmo]
                    invoke usys.u_syscall5
                    sh_i += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := dst_va
                a3 = mem64[stack + frame.psz]
                invoke usys.u_syscall5
                goto .done

            .unmap_fail:
                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := dst_va
                a3 = mem64[stack + frame.psz]
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := pack_h
                invoke usys.u_syscall5
                pack_h = 0
            .done:
                r0 := pack_h
            end
            ret
        end

    // overseer_push_icons_toml() — if /icons.toml exists on GFS root, sends SUP_MSG_LEDGER_DATA (204) to screen.gex!
    align 4
    overseer_push_icons_toml:
        do
            let fh @ abi.s0, fvmo @ abi.s1, fva @ abi.s2, flen @ abi.s3, fmap @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, k_gfs_root_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .done
                end
                addr @t0, k_screen_ctl_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end

                a0 = sc.SYS_FILE_OPEN
                addr @a2, str_icons_toml
                a3 = 10
                a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                fh := r0

                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, k_gfs_stat_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    invoke usys.u_syscall5
                    goto .done
                end
                addr @t0, k_gfs_stat_buf
                flen = mem64[t0 + devt.FileStat.size_bytes]
                if flen == 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    invoke usys.u_syscall5
                    goto .done
                end
                movi @t0, 3900
                if flen >u t0 then
                    flen := t0
                end

                a0 = sc.SYS_FILE_AS_VMO
                a1 := fh
                a2 = 0
                invoke usys.u_syscall5
                t0 := r1
                fvmo := r0
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := fh
                invoke usys.u_syscall5
                if t0 ~= err.OK then
                    goto .done
                end

                fmap = flen
                movi @t0, typ.PAGE_OFFSET_MASK
                fmap += t0
                movi @t0, typ.PAGE_MASK
                fmap &= t0
                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := fvmo
                a3 = 0
                a4 := fmap
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fvmo
                    invoke usys.u_syscall5
                    goto .done
                end
                fva := r0

                // Build WinMsgHeader (kind=204 SUP_MSG_LEDGER_DATA) + raw TOML bytes in k_ledger_buf
                addr @t0, k_ledger_buf
                t1 = 204
                mem16[t0 + 0] = t1
                t1 = 0
                mem16[t0 + 2] = t1
                t1 := flen
                t1 += 16
                mem32[t0 + 4] = t1:32
                t1 = 0
                mem32[t0 + 8] = t1:32
                mem32[t0 + 12] = flen:32

                t0 += 16
                a2 = 0
                while a2 <u flen do
                    t1 = mem8[fva + a2]
                    mem8[t0 + a2] = t1
                    a2 += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := fva
                a3 := fmap
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := fvmo
                invoke usys.u_syscall5

                addr @t0, k_chan_desc
                addr @t1, k_ledger_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                t1 := flen
                t1 += 16
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_SEND
                addr @t1, k_screen_ctl_h
                a1 = mem64[t1]
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            .done:
            end
            ret
        end

    // overseer_handle_screen_ctl() — drains k_screen_ctl_h; handles SAVE_LEDGER (205), LAUNCH_APP (201), SHUTDOWN (206)!
    // Returns ret0 = 1 if clean system shutdown was requested, else 0.
    align 4
    overseer_handle_screen_ctl:
        do
            let blen @ abi.s0, tx_id @ abi.s1, wpt @ abi.s2, dlen @ abi.s3, shut @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                shut = 0
            .drain:
                addr @t0, k_screen_ctl_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .done
                end
                addr @t0, k_chan_desc
                addr @t1, k_ledger_buf
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                movi @t1, 4096
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                t1 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                a0 = sc.SYS_CHAN_RECV
                a2 := t0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                blen := r0
                movi @t0, 0xffffffff
                blen &= t0
                if blen <u 16 then
                    goto .drain
                end

                addr @t0, k_ledger_buf
                a0 = mem16[t0 + 0]
                if a0 == 206 then                                   // SUP_MSG_SHUTDOWN
                    shut = 1
                    goto .done
                end
                if a0 == 201 then                                   // SUP_MSG_LAUNCH_APP (aux=1 -> "open about", aux=3 -> "open uikit")
                    addr @t0, k_ledger_buf
                    a1:32 = mem32[t0 + 12]
                    addr @t1, k_msg_buf
                    if a1:32 == 3 then
                        addr @a2, str_verb_open_uikit
                    else
                        addr @a2, str_verb_open_about
                    end
                    a3 = 0
                    while a3 <u 10 do
                        a4 = mem8[a2 + a3]
                        mem8[t1 + a3] = a4
                        a3 += 1
                    end
                    a4 = 0
                    mem8[t1 + 10] = a4
                    a0 = 10
                    a1 = 1                                          // quiet=1 (no shell reply)
                    invoke overseer_handle_open_gui
                    goto .drain
                end
                if a0 ~= 205 then                                   // SUP_MSG_SAVE_LEDGER
                    goto .drain
                end
                dlen = blen
                dlen -= 16
                movi @t0, 3900
                if dlen >u t0 then
                    dlen := t0
                end

                addr @t0, k_gfs_root_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .drain                                     // diskless boot: live in-memory only!
                end

                // Atomic CoW GFS write to /icons.toml
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .drain
                end
                wpt := r0

                a0 = sc.SYS_FS_TX_BEGIN
                addr @t0, k_gfs_root_h
                a1 = mem64[t0]
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := wpt
                    invoke usys.u_syscall5
                    goto .drain
                end
                tx_id := r0

                // Zero k_ledger_txop & stage CREATE_FILE "icons.toml" (ignore ERR_EXISTS)
                addr @t0, k_ledger_txop
                a2 = 0
                t1 = 0
                while a2 <u devt.FsTxOp.SIZE do
                    mem8[t0 + a2] = t1
                    a2 += 1
                end
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_icons_toml
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 10
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                a0 = sc.SYS_FS_TX_STAGE
                addr @t1, k_gfs_root_h
                a1 = mem64[t1]
                a2 := tx_id
                a3 := t0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                // Stage WRITE_EXTENT "icons.toml" [0..dlen)
                addr @t0, k_ledger_txop
                a2 = 0
                t1 = 0
                while a2 <u devt.FsTxOp.SIZE do
                    mem8[t0 + a2] = t1
                    a2 += 1
                end
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_icons_toml
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 10
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                addr @t1, k_ledger_buf
                t1 += 16
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                mem32[t0 + devt.FsTxOp.data_len] = dlen:32
                t1 = 0
                mem32[t0 + devt.FsTxOp.file_off] = t1:32

                a0 = sc.SYS_FS_TX_STAGE
                addr @t1, k_gfs_root_h
                a1 = mem64[t1]
                a2 := tx_id
                a3 := t0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_FS_TX_ABORT
                    addr @t1, k_gfs_root_h
                    a1 = mem64[t1]
                    a2 := tx_id
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := wpt
                    invoke usys.u_syscall5
                    goto .drain
                end

                a0 = sc.SYS_FS_TX_COMMIT
                addr @t1, k_gfs_root_h
                a1 = mem64[t1]
                a2 := tx_id
                a3 := wpt
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    a0 = sc.SYS_PORT_WAIT
                    a1 := wpt
                    addr @a2, k_ledger_ev
                    a3 = 1
                    a4 = 0
                    invoke usys.u_syscall5
                    addr @a0, msg_k_ledg_ok
                    invoke log_cstr
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := wpt
                invoke usys.u_syscall5
                goto .drain
            .done:
                r0 := shut
            end
            ret
        end

    // overseer_make_entropy_vmo(arg0=job_h) -> ret0=vmo_h (0 if RNG unavailable)
    // Reads 64 hardware random bytes from k_rng_dev_h into a fresh 4096B NX VmObj:
    //   [0x00..0x08) = u64 64 (valid byte length)
    //   [0x08..0x48) = 64 hardware random bytes
    // Immediately zeros k_rng_buf in overseer before returning!
    align 4
    overseer_make_entropy_vmo:
        do
            let job_h @ abi.s0, vmo_h @ abi.s1, dst_va @ abi.s2, idx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                job_h = a0
                vmo_h = 0

                addr @t0, k_rng_dev_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .done
                end

                a0 = sc.SYS_DEV_CONTROL
                a2 = devt.DEV_OP_RNG_READ
                addr @a3, k_rng_buf
                a4 = 64
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .zero_buf
                end
                if r0 <u 64 then
                    goto .zero_buf
                end

                a0 = sc.SYS_VMOBJ_CREATE
                a1 := job_h
                movi @a2, typ.PAGE_SIZE
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .zero_buf
                end
                vmo_h := r0

                movi @a0, H_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                    vmo_h = 0
                    goto .zero_buf
                end
                dst_va := r0

                t0 = 64
                mem64[dst_va + 0] = t0
                addr @a1, k_rng_buf
                a0 = dst_va
                a0 += 8
                idx = 0
                while idx <u 64 do
                    t0 = mem8[a1 + idx]
                    mem8[a0 + idx] = t0
                    idx += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, H_SELF_SPACE
                a2 := dst_va
                movi @a3, typ.PAGE_SIZE
                invoke usys.u_syscall5

            .zero_buf:
                // Scrub k_rng_buf immediately so overseer retains zero seed bytes!
                addr @a0, k_rng_buf
                t1 = 0
                idx = 0
                while idx <u 64 do
                    mem64[a0 + idx] = t1
                    idx += 8
                end
            .done:
                r0 := vmo_h
            end
            ret
        end

    // overseer_close_h(arg0=ptr_to_u64_handle) — closes non-zero handle & clears slot to 0
    align 4
    overseer_close_h:
        do
            let p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, align 16
                p = a0
                a1 = mem64[p]
                if a1 ~= 0 then
                    t0 = 0
                    mem64[p] = t0
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // overseer_kill_job(arg0=ptr_to_job_h, arg1=ptr_to_proc_h) — kills Job & closes both handles
    align 4
    overseer_kill_job:
        do
            let jp @ abi.s0, pp @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, abi.s0, abi.s1, align 16
                jp = a0
                pp = a1
                if jp ~= 0 then
                    a1 = mem64[jp]
                    if a1 ~= 0 then
                        a0 = sc.SYS_JOB_KILL
                        invoke usys.u_syscall5
                        a0 := jp
                        invoke overseer_close_h
                    end
                end
                if pp ~= 0 then
                    a0 := pp
                    invoke overseer_close_h
                end
            end
            ret
        end

    // overseer_cleanup_cohort() — kills & closes prior agent/netd Jobs & any unmoved channel ends
    align 4
    overseer_cleanup_cohort:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a0, k_agent_job_h
                addr @a1, k_agent_proc_h
                invoke overseer_kill_job
                addr @a0, k_netd_job_h
                addr @a1, k_netd_proc_h
                invoke overseer_kill_job
                addr @a0, k_fbterm_job_h
                addr @a1, k_fbterm_proc_h
                invoke overseer_kill_job
                addr @a0, k_agent_sh
                invoke overseer_close_h
                addr @a0, k_net_a_cli
                invoke overseer_close_h
                addr @a0, k_net_s_cli
                invoke overseer_close_h
                addr @a0, k_ent_vmo_h
                invoke overseer_close_h
                addr @a0, k_fb_sh_con
                invoke overseer_close_h
            end
            ret
        end

    // overseer_kill_all_jobs() — kills & closes shell, agent, netd Jobs and session handles
    align 4
    overseer_kill_all_jobs:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, align 16
                addr @a0, k_job_h
                addr @a1, k_proc_h
                invoke overseer_kill_job
                addr @a0, k_ctl_h
                invoke overseer_close_h
                invoke overseer_cleanup_cohort
            end
            ret
        end

    // overseer_streq(arg0=buf, arg1=len, arg2=pat) -> ret0=1 if exact match else 0
    align 4
    overseer_streq:
        do
            let buf @ abi.arg0, n @ abi.arg1, pat @ abi.arg2, k @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            k = 0
            while k <u n do
                t0 = mem8[buf + k]
                t1 = mem8[pat + k]
                if t1 == 0 then
                    r0 = 0
                    ret
                end
                if t0 ~= t1 then
                    r0 = 0
                    ret
                end
                k += 1
            end
            t1 = mem8[pat + k]
            if t1 == 0 then
                r0 = 1
            else
                r0 = 0
            end
            ret
        end

    // overseer_fmt_u64(arg0=val, arg1=dst) -> ret0=len (writes ASCII decimal digits, no NUL)
    align 4
    overseer_fmt_u64:
        do
            let val @ abi.s0, dst @ abi.s1, cnt @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(rev: u8[24]), align 16
                val = a0
                dst = a1
                cnt = 0
                if val == 0 then
                    t0 = '0'
                    mem8[dst] = t0
                    r0 = 1
                    goto .done
                end
                while val ~= 0 do
                    t1 = 10
                    if_arch x86
                        mov rax, @val
                        xor edx, edx
                        div @t1
                        mov @val, rax
                        mov @t0, rdx
                    elseif_arch aarch64
                        udiv @a0, @val, @t1
                        msub @t0, @a0, @t1, @val
                        mov @val, @a0
                    end
                    t0 += '0'
                    addr_stack @a0, frame.rev
                    mem8[a0 + cnt] = t0
                    cnt += 1
                end
                i = 0
                while i <u cnt do
                    addr_stack @a0, frame.rev
                    t1 = cnt
                    t1 -= 1
                    t1 -= i
                    t0 = mem8[a0 + t1]
                    mem8[dst + i] = t0
                    i += 1
                end
                r0 := cnt
            .done:
            end
            ret
        end

    // overseer_handle_spawn(arg0=msg_len, arg1=hcnt)
    // Handles `spawn <name>` control verb on k_ctl_h with strict allowlist & bounded 4 MiB child Job.
    // Expects exactly 2 handles in k_h_rx[0..1]: (child_io_h -> Slot 4, child_ctl_h -> Slot 5).
    align 4
    overseer_handle_spawn:
        do
            let mlen @ abi.s0, hcnt @ abi.s1, io_h @ abi.s2, ctl_h @ abi.s3, cjob_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(img_h: u64, cproc_h: u64, own_img: u64), align 16
                mlen = a0
                hcnt = a1
                io_h = 0
                ctl_h = 0
                cjob_h = 0
                t1 = 0
                mem64[stack + frame.img_h] = t1
                mem64[stack + frame.cproc_h] = t1
                mem64[stack + frame.own_img] = t1

                // 1. Require exact hcnt == 2 (k_h_rx[0] = child_io_h, k_h_rx[1] = child_ctl_h)!
                if hcnt ~= 2 then
                    io_h = 0
                    while io_h <u hcnt do
                        addr @t0, k_h_rx
                        t1 = io_h
                        t1 <<= 3
                        a1 = mem64[t0 + t1]
                        if a1 ~= 0 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                        io_h += 1
                    end
                    addr @a0, msg_k_err
                    a1 = 0
                    a2 = 0
                    invoke overseer_send_reply
                    goto .done
                end

                addr @t0, k_h_rx
                io_h = mem64[t0 + 0]
                ctl_h = mem64[t0 + 8]
                if io_h == 0 then
                    goto .fail
                end
                if ctl_h == 0 then
                    goto .fail
                end

                // 2. Match exact builtin allowlist ("clock", "kahlua") OR explicit disk path "/bin/<name>.gex"!
                addr @a0, k_msg_buf
                a1 := mlen
                addr @a2, str_verb_spawn_clock
                invoke overseer_streq
                if r0 ~= 0 then
                    addr @t0, k_clock_img_h
                    t1 = mem64[t0]
                    mem64[stack + frame.img_h] = t1
                else
                    addr @a0, k_msg_buf
                    a1 := mlen
                    addr @a2, str_verb_spawn_kahlua
                    invoke overseer_streq
                    if r0 ~= 0 then
                        addr @t0, k_kahlua_img_h
                        t1 = mem64[t0]
                        mem64[stack + frame.img_h] = t1
                    else
                        // Explicit disk-backed GEX1 path: "start /apps/<name>.gex" (17..240 bytes)
                        if mlen >=u 17 then
                            if mlen <=u 240 then
                                addr @a0, k_msg_buf
                                a1 = 12
                                addr @a2, str_verb_spawn_bin
                                invoke overseer_streq
                                if r0 ~= 0 then
                                    // Validate single component k_msg_buf[12..mlen):
                                    // - first char != '.' (prevents '.gex', '.', '..')
                                    // - every char in [A-Za-z0-9._-] (rejects '/', '..', NUL, spaces)
                                    // - ends with exact ".gex"
                                    addr @a0, k_msg_buf
                                    t0 = mem8[a0 + 12]
                                    if t0 == '.' then
                                        goto .fail
                                    end
                                    a1 = 12
                                    while a1 <u mlen do
                                        t0 = mem8[a0 + a1]
                                        t1 = 0
                                        if t0 >=u 'a' then
                                            if t0 <=u 'z' then
                                                t1 = 1
                                            end
                                        end
                                        if t0 >=u 'A' then
                                            if t0 <=u 'Z' then
                                                t1 = 1
                                            end
                                        end
                                        if t0 >=u '0' then
                                            if t0 <=u '9' then
                                                t1 = 1
                                            end
                                        end
                                        if t0 == '.' then
                                            t1 = 1
                                        elseif t0 == '_' then
                                            t1 = 1
                                        elseif t0 == '-' then
                                            t1 = 1
                                        end
                                        if t1 == 0 then
                                            goto .fail
                                        end
                                        a1 += 1
                                    end
                                    a1 = mlen
                                    a1 -= 4
                                    a0 += a1
                                    t0 = mem8[a0 + 0]
                                    if t0 ~= '.' then
                                        goto .fail
                                    end
                                    t0 = mem8[a0 + 1]
                                    if t0 ~= 'g' then
                                        goto .fail
                                    end
                                    t0 = mem8[a0 + 2]
                                    if t0 ~= 'e' then
                                        goto .fail
                                    end
                                    t0 = mem8[a0 + 3]
                                    if t0 ~= 'x' then
                                        goto .fail
                                    end

                                    // Pass relative GFS path "apps/<name>.gex" = &k_msg_buf[7], len = mlen - 7
                                    addr @a0, k_msg_buf
                                    a0 += 7
                                    a1 = mlen
                                    a1 -= 7
                                    invoke overseer_load_gfs_gex
                                    if r0 ~= 0 then
                                        mem64[stack + frame.img_h] = r0
                                        t1 = 1
                                        mem64[stack + frame.own_img] = t1
                                    end
                                end
                            end
                        end
                    end
                end

                t1 = mem64[stack + frame.img_h]
                if t1 == 0 then
                    goto .fail
                end

                // 3. Create bounded child Job parented to k_job_h (killing shell's Job kills all child panes!)
                addr @t0, k_job_h
                a1 = mem64[t0]
                if a1 == 0 then
                    goto .fail
                end
                a0 = sc.SYS_JOB_CREATE
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                cjob_h := r0

                // Set RAM-scaled quota on child_job_h (4..128 MiB, 64 handles)
                movi @a0, 4194304
                a1 = 4
                movi @a2, 134217728
                invoke supervisor_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 64
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := cjob_h
                addr @a2, quota_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 4. Build 2 grants in grants_buf (ONLY virtual pane console & ctl; ZERO host caps!):
                //    Slot 4 (H_PANE_CONSOLE) = k_h_rx[0] (GRANT_MOVE, RIGHT_ALL)
                //    Slot 5 (H_PANE_CTL)     = k_h_rx[1] (GRANT_MOVE, RIGHT_ALL)
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = io_h
                t1 = 4
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                mem64[t0 + st.HandleGrant.src_handle] = ctl_h
                t1 = 5
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                // 5. Spawn child suspended via SYS_PROC_SPAWN (stack_bytes = 65536, entry_arg = 0)
                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 2
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = st.SPAWN_SUSPENDED
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := cjob_h
                a2 = mem64[stack + frame.img_h]
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                mem64[stack + frame.cproc_h] = r0
                // Both io_h and ctl_h were GRANT_MOVE'd into the child on SYS_PROC_SPAWN success!
                io_h = 0
                ctl_h = 0

                // 6. Start child via SYS_PROC_START(child_proc_h)
                a0 = sc.SYS_PROC_START
                a1 = mem64[stack + frame.cproc_h]
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 7. Close ephemeral disk-backed exec VMO (if own_img != 0) & child_job_h!
                t0 = mem64[stack + frame.own_img]
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.img_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                        t1 = 0
                        mem64[stack + frame.img_h] = t1
                    end
                end
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := cjob_h
                invoke usys.u_syscall5
                cjob_h = 0

                // 8. Reply "ok\n" with 1 moved handle (child_proc_h, GRANT_MOVE, RIGHT_WAIT|RIGHT_KILL|RIGHT_INSPECT)
                addr @a0, msg_k_ok
                a1 = mem64[stack + frame.cproc_h]
                movi @a2, typ.RIGHT_WAIT | typ.RIGHT_KILL | typ.RIGHT_INSPECT
                invoke overseer_send_reply
                if r0 ~= err.OK then
                    a0 = sc.SYS_PROC_KILL
                    a1 = mem64[stack + frame.cproc_h]
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.cproc_h]
                    invoke usys.u_syscall5
                end
                goto .done

            .fail:
                t0 = mem64[stack + frame.own_img]
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.img_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                end
                if io_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := io_h
                    invoke usys.u_syscall5
                end
                if ctl_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := ctl_h
                    invoke usys.u_syscall5
                end
                if cjob_h ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := cjob_h
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cjob_h
                    invoke usys.u_syscall5
                end
                a1 = mem64[stack + frame.cproc_h]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    invoke usys.u_syscall5
                end
                addr @a0, msg_k_err
                a1 = 0
                a2 = 0
                invoke overseer_send_reply

            .done:
            end
            ret
        end

    // overseer_handle_open_gui(arg0=mlen) — launches graphical app with ONLY Slot 3 H_APP_WINDOW!
    // Supports "open about" (initrd about.gex) or "open /apps/<name>.gex" (GFS disk).
    align 4
    overseer_handle_open_gui:
        do
            let in_mlen @ abi.arg0, in_quiet @ abi.arg1
            let mlen @ abi.s0, cjob_h @ abi.s1, comp_h @ abi.s2, app_h @ abi.s3, cproc_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(img_h: u64, img_owned: u64, quiet: u64), align 16
                mlen = in_mlen
                mem64[stack + frame.quiet] = in_quiet
                cjob_h = 0
                comp_h = 0
                app_h = 0
                cproc_h = 0
                t0 = 0
                mem64[stack + frame.img_h] = t0
                mem64[stack + frame.img_owned] = t0

                // Require active screen.gex supervisor channel!
                addr @t0, k_screen_ctl_h
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .fail
                end

                // Resolve image: "open about" / "open uikit" / "open canvas" (initrd) or "open /apps/<name>.gex" (GFS)
                addr @a0, k_msg_buf
                a1 := mlen
                addr @a2, str_verb_open_about
                invoke overseer_streq
                if r0 ~= 0 then
                    addr @t0, k_about_img_h
                    t0 = mem64[t0]
                    mem64[stack + frame.img_h] = t0
                else
                    addr @a0, k_msg_buf
                    a1 := mlen
                    addr @a2, str_verb_open_uikit
                    invoke overseer_streq
                    if r0 ~= 0 then
                        addr @t0, k_uikit_img_h
                        t0 = mem64[t0]
                        mem64[stack + frame.img_h] = t0
                    else
                        addr @a0, k_msg_buf
                        a1 := mlen
                        addr @a2, str_verb_open_canvas
                        invoke overseer_streq
                        if r0 ~= 0 then
                            addr @t0, k_canvas_img_h
                            t0 = mem64[t0]
                            mem64[stack + frame.img_h] = t0
                        elseif mlen >=u 16 then
                            if mlen <=u 240 then
                                addr @a0, k_msg_buf
                                a1 = 11
                                addr @a2, str_verb_open_bin
                                invoke overseer_streq
                                if r0 ~= 0 then
                                    addr @a0, k_msg_buf
                                    a0 += 6                         // "apps/<name>.gex"
                                    a1 := mlen
                                    a1 -= 6
                                    invoke overseer_load_gfs_gex
                                    if r0 ~= 0 then
                                        mem64[stack + frame.img_h] = r0
                                        t0 = 1
                                        mem64[stack + frame.img_owned] = t0
                                    end
                                end
                            end
                        end
                    end
                end
                t0 = mem64[stack + frame.img_h]
                if t0 == 0 then
                    goto .fail
                end

                // Create fresh window ChannelEnd pair (comp_h -> screen.gex, app_h -> child Slot 3)
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                addr @a4, k_h_tx
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, k_h_tx
                comp_h = mem64[t0 + 0]
                app_h  = mem64[t0 + 8]

                // Create RAM-scaled child GUI Job (8..256 MiB, 64 handles max)
                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                cjob_h := r0
                movi @a0, 8388608
                a1 = 4
                movi @a2, 268435456
                invoke supervisor_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 64
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := cjob_h
                addr @a2, quota_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // Single grant: ONLY Slot 3 (H_APP_WINDOW) = app_h (GRANT_MOVE)!
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = app_h
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                t1 = 1
                mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 65536
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                a1 := cjob_h
                a2 = mem64[stack + frame.img_h]
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                cproc_h := r0
                app_h = 0                                   // moved into child

                // Hand comp_h to screen.gex over k_screen_ctl_h (SUP_MSG_APP_STARTED = 202) via HandleGrant!
                addr @t0, k_open_hdr
                t1 = 202
                mem16[t0 + 0] = t1
                t1 = 0
                mem16[t0 + 2] = t1
                t1 = 16
                mem32[t0 + 4] = t1:32
                t1 = 0
                mem64[t0 + 8] = t1
                addr @t1, k_gr_one
                mem64[t1 + st.HandleGrant.src_handle] = comp_h
                a0 = 0
                mem32[t1 + st.HandleGrant.dst_slot] = a0:32
                movi @a0, typ.RIGHT_ALL
                mem32[t1 + st.HandleGrant.rights_mask] = a0:32
                a0 = st.GRANT_MOVE
                mem32[t1 + st.HandleGrant.flags] = a0:32
                a0 = 0
                mem32[t1 + st.HandleGrant.pad] = a0:32
                addr @a2, k_chan_desc
                mem64[a2 + ipc.ChanMsgDesc.bytes_ptr] = t0
                a0 = 16
                mem32[a2 + ipc.ChanMsgDesc.bytes_len] = a0:32
                mem64[a2 + ipc.ChanMsgDesc.handles_ptr] = t1
                a0 = 1
                mem32[a2 + ipc.ChanMsgDesc.handles_len] = a0:32
                a0 = 0
                mem32[a2 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[a2 + ipc.ChanMsgDesc.pad] = a0:32
                a0 = sc.SYS_CHAN_SEND
                addr @t0, k_screen_ctl_h
                a1 = mem64[t0]
                a3 = 0
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                comp_h = 0                                  // moved to screen.gex

                // Drop supervisor's temp handles (app continues running independently in its Job!)
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := cproc_h
                invoke usys.u_syscall5
                a0 = sc.SYS_HANDLE_CLOSE
                a1 := cjob_h
                invoke usys.u_syscall5
                t0 = mem64[stack + frame.img_owned]
                if t0 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.img_h]
                    invoke usys.u_syscall5
                end
                t0 = mem64[stack + frame.quiet]
                if t0 == 0 then
                    addr @a0, msg_k_ok
                    a1 = 0
                    a2 = 0
                    invoke overseer_send_reply
                end
                goto .done

            .fail:
                t0 = mem64[stack + frame.img_owned]
                if t0 ~= 0 then
                    a1 = mem64[stack + frame.img_h]
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        invoke usys.u_syscall5
                    end
                end
                if comp_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := comp_h
                    invoke usys.u_syscall5
                end
                if app_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := app_h
                    invoke usys.u_syscall5
                end
                if cjob_h ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := cjob_h
                    invoke usys.u_syscall5
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cjob_h
                    invoke usys.u_syscall5
                end
                if cproc_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cproc_h
                    invoke usys.u_syscall5
                end
                t0 = mem64[stack + frame.quiet]
                if t0 == 0 then
                    addr @a0, msg_k_err
                    a1 = 0
                    a2 = 0
                    invoke overseer_send_reply
                end
            .done:
            end
            ret
        end

    align 4
    run_pid1_supervisor:
        do
            let pt_h @ abi.s0, r_b @ abi.s1, r_c @ abi.s2, r_d @ abi.s3, r_e @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @a0, msg_k_online
                invoke log_cstr

                t1 = 0
                addr @t0, k_restarts
                mem64[t0] = t1
                addr @t0, k_job_h
                mem64[t0] = t1
                addr @t0, k_proc_h
                mem64[t0] = t1
                addr @t0, k_ctl_h
                mem64[t0] = t1
                addr @t0, k_initrd_va
                mem64[t0] = t1
                addr @t0, k_agent_img_h
                mem64[t0] = t1
                addr @t0, k_netd_img_h
                mem64[t0] = t1
                addr @t0, k_clock_img_h
                mem64[t0] = t1
                addr @t0, k_kahlua_img_h
                mem64[t0] = t1
                addr @t0, k_net_dev_h
                mem64[t0] = t1
                addr @t0, k_netd_job_h
                mem64[t0] = t1
                addr @t0, k_netd_proc_h
                mem64[t0] = t1
                addr @t0, k_agent_job_h
                mem64[t0] = t1
                addr @t0, k_agent_proc_h
                mem64[t0] = t1
                addr @t0, k_agent_sh
                mem64[t0] = t1
                addr @t0, k_net_a_cli
                mem64[t0] = t1
                addr @t0, k_net_s_cli
                mem64[t0] = t1
                addr @t0, k_blk_dev_h
                mem64[t0] = t1
                addr @t0, k_gfs_root_h
                mem64[t0] = t1
                addr @t0, k_init_lua_h
                mem64[t0] = t1
                addr @t0, k_rng_dev_h
                mem64[t0] = t1
                addr @t0, k_ent_vmo_h
                mem64[t0] = t1
                addr @t0, k_fbterm_img_h
                mem64[t0] = t1
                addr @t0, k_disp_dev_h
                mem64[t0] = t1
                addr @t0, k_in_dev_h
                mem64[t0] = t1
                addr @t0, k_fbterm_job_h
                mem64[t0] = t1
                addr @t0, k_fbterm_proc_h
                mem64[t0] = t1
                addr @t0, k_fb_sh_con
                mem64[t0] = t1

                // Pre-carve & cache sealed agent.gex, netd.gex, and NX data VMO init.lua from Slot 5 RO initrd!
                addr @a0, str_agent_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_agent_img_h
                mem64[t0] = r0

                addr @a0, str_netd_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_netd_img_h
                mem64[t0] = r0

                addr @a0, str_init_lua
                invoke overseer_load_initrd_data_vmo
                addr @t0, k_init_lua_h
                mem64[t0] = r0

                // Pre-carve & cache allowlisted child pane GEX images (0 if absent from initrd!)
                addr @a0, str_clock_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_clock_img_h
                mem64[t0] = r0

                addr @a0, str_kahlua_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_kahlua_img_h
                mem64[t0] = r0

                addr @a0, str_fbterm_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_fbterm_img_h
                mem64[t0] = r0

                addr @a0, str_about_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_about_img_h
                mem64[t0] = r0

                addr @a0, str_uikit_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_uikit_img_h
                mem64[t0] = r0

                addr @a0, str_canvas_gex
                invoke overseer_load_initrd_gex
                addr @t0, k_canvas_img_h
                mem64[t0] = r0

                // Open DEV_KIND_BLK ONCE with flags = 0 (non-exclusive; NEVER auto-format!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_BLK
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_blk_dev_h
                    mem64[t0] = r0
                    a1 := r0
                    a0 = sc.SYS_DEV_CONTROL
                    a2 = devt.DEV_OP_GFS_MOUNT
                    a3 = 0
                    a4 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, k_gfs_root_h
                        mem64[t0] = r0
                        addr @a0, msg_k_gfs_ok
                        invoke log_cstr
                    else
                        addr @t0, k_gfs_root_h
                        t1 = 0
                        mem64[t0] = t1
                        addr @a0, msg_k_gfs_eph
                        invoke log_cstr
                    end
                else
                    addr @a0, msg_k_gfs_eph
                    invoke log_cstr
                end

                // Open DEV_KIND_RNG ONCE (0 if unavailable -> agent runs without HW entropy seed)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_RNG
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_rng_dev_h
                    mem64[t0] = r0
                end

                // Open DEV_KIND_NET ONCE (0 if no NIC present -> degrade gracefully without netd)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_NET
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_net_dev_h
                    mem64[t0] = r0
                end

                // Open DEV_KIND_DISPLAY ONCE (0 if headless serial -> shell uses H_CONSOLE directly!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_DISPLAY
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_disp_dev_h
                    mem64[t0] = r0
                end

                // Open canonical seat DEV_KIND_INPUT ONCE (granted to fbterm.gex as Slot 6!)
                a0 = sc.SYS_DEV_OPEN
                a1 = devt.DEV_KIND_INPUT
                a2 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, k_in_dev_h
                    mem64[t0] = r0
                end

                // Create overseer's single supervision Port!
                a0 = sc.SYS_PORT_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 16
                a3 = 0
                invoke usys.u_syscall5
                pt_h := r0

            .spawn_shell:
                // Ensure any prior cohort (agent + netd) is cleanly killed & closed before spawning fresh cohort!
                invoke overseer_cleanup_cohort

                addr @a0, msg_k_spawn
                invoke log_cstr

                // 0a. If netd.gex and DEV_KIND_NET are both available, spawn netd in its own 16 MiB Job!
                addr @t0, k_netd_img_h
                a0 = mem64[t0]
                addr @t0, k_net_dev_h
                a1 = mem64[t0]
                if a0 ~= 0 then
                    if a1 ~= 0 then
                        // Create channel pair 1: (net_a_cli, net_a_srv) for agent
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, m5_ends
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .netd_done
                        end
                        addr @t0, m5_ends
                        r_b = mem64[t0 + 0]                 // net_a_cli -> agent Slot 4
                        r_c = mem64[t0 + 8]                 // net_a_srv -> netd Slot 4

                        // Create channel pair 2: (net_s_cli, net_s_srv) for shell
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, m5_ends
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            goto .netd_done
                        end
                        addr @t0, m5_ends
                        r_d = mem64[t0 + 0]                 // net_s_cli -> shell Slot 6
                        r_e = mem64[t0 + 8]                 // net_s_srv -> netd Slot 5

                        // Create bounded 16 MiB Job for netd
                        a0 = sc.SYS_JOB_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_d
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_e
                            invoke usys.u_syscall5
                            goto .netd_done
                        end
                        addr @t0, k_netd_job_h
                        mem64[t0] = r0

                        movi @a0, 16777216                  // 16..256 MiB RAM-scaled cap for netd
                        a1 = 4
                        movi @a2, 268435456
                        invoke supervisor_scale_quota
                        addr @t0, quota_buf
                        mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                        t1 = 100
                        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                        t1 = 64
                        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                        t1 = 0
                        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                        mem64[t0 + st.JobQuotaDesc.flags] = t1
                        a0 = sc.SYS_JOB_SET_QUOTA
                        addr @t0, k_netd_job_h
                        a1 = mem64[t0]
                        addr @a2, quota_buf
                        invoke usys.u_syscall5

                        // Pre-wire netd HandleGrant[3]:
                        //   Slot 3 = k_net_dev_h (GRANT_DUP, RIGHT_ALL)
                        //   Slot 4 = net_a_srv   (GRANT_MOVE, RIGHT_ALL)
                        //   Slot 5 = net_s_srv   (GRANT_MOVE, RIGHT_ALL)
                        addr @t0, grants_buf
                        addr @a0, k_net_dev_h
                        t1 = mem64[a0]
                        mem64[t0 + st.HandleGrant.src_handle] = t1
                        t1 = 3
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = 0                              // GRANT_DUP (retain k_net_dev_h across respawns!)
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = r_c
                        t1 = 4
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = r_e
                        t1 = 5
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        addr @t0, desc_buf
                        addr @t1, grants_buf
                        mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                        t1 = 3
                        mem32[t0 + st.ProcSpawnDesc.grants_len] = t1:32
                        t1 = 0
                        mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                        movi @t1, 32768
                        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                        t1 = 0
                        mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                        mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                        mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                        mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                        mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                        a0 = sc.SYS_PROC_SPAWN
                        addr @t0, k_netd_job_h
                        a1 = mem64[t0]
                        addr @t0, k_netd_img_h
                        a2 = mem64[t0]
                        addr @a3, desc_buf
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, k_netd_proc_h
                            mem64[t0] = r0
                            addr @t0, k_net_a_cli
                            mem64[t0] = r_b
                            addr @t0, k_net_s_cli
                            mem64[t0] = r_d
                            addr @a0, msg_k_netd
                            invoke log_cstr
                        else
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_d
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_e
                            invoke usys.u_syscall5
                            addr @a0, k_netd_job_h
                            addr @a1, k_netd_proc_h
                            invoke overseer_kill_job
                        end
                    end
                end
            .netd_done:

                // 0b. If agent.gex is cached, spawn isolated agent.gex in its own 16 MiB Job (ZERO console/fs/dev handles!)
                addr @t0, k_agent_img_h
                t1 = mem64[t0]
                if t1 ~= 0 then
                    a0 = sc.SYS_CHAN_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 16
                    a3 = 0
                    addr @a4, m5_ends
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        addr @a0, k_net_a_cli
                        invoke overseer_close_h
                        goto .agent_done
                    end
                    addr @t0, m5_ends
                    r_b = mem64[t0 + 0]                     // ag_cli -> shell Slot 5
                    r_c = mem64[t0 + 8]                     // ag_srv -> agent Slot 3

                    a0 = sc.SYS_JOB_CREATE
                    movi @a1, H_ROOT_JOB
                    a2 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_b
                        invoke usys.u_syscall5
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_c
                        invoke usys.u_syscall5
                        addr @a0, k_net_a_cli
                        invoke overseer_close_h
                        goto .agent_done
                    end
                    addr @t0, k_agent_job_h
                    mem64[t0] = r0

                    movi @a0, 16777216                      // 16..256 MiB RAM-scaled cap for agent
                    a1 = 4
                    movi @a2, 268435456
                    invoke supervisor_scale_quota
                    addr @t0, quota_buf
                    mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                    t1 = 100
                    mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                    t1 = 64
                    mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                    t1 = 0
                    mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                    mem64[t0 + st.JobQuotaDesc.flags] = t1
                    a0 = sc.SYS_JOB_SET_QUOTA
                    addr @t0, k_agent_job_h
                    a1 = mem64[t0]
                    addr @a2, quota_buf
                    invoke usys.u_syscall5

                    // Mint fresh 64B hardware entropy RO VMO in agent's Job (zero raw RNG handle!)
                    addr @t0, k_agent_job_h
                    a0 = mem64[t0]
                    invoke overseer_make_entropy_vmo
                    addr @t0, k_ent_vmo_h
                    mem64[t0] = r0

                    // Pre-wire agent HandleGrant[1..3]:
                    //   Slot 3 = ag_srv      (GRANT_MOVE, RIGHT_ALL)
                    //   Slot 4 = net_a_cli   (GRANT_MOVE, RIGHT_ALL, if netd online)
                    //   Slot 5 = k_ent_vmo_h (GRANT_MOVE, RIGHT_READ | RIGHT_MAP, if RNG online)
                    addr @t0, grants_buf
                    mem64[t0 + st.HandleGrant.src_handle] = r_c
                    t1 = 3
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32

                    r_d = 1
                    addr @a0, k_net_a_cli
                    a1 = mem64[a0]
                    if a1 ~= 0 then
                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = a1
                        t1 = 4
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32
                        r_d += 1
                    end

                    addr @a0, k_ent_vmo_h
                    a1 = mem64[a0]
                    if a1 ~= 0 then
                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = a1
                        t1 = 5
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32
                        r_d += 1
                    end

                    addr @t0, desc_buf
                    addr @t1, grants_buf
                    mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                    mem32[t0 + st.ProcSpawnDesc.grants_len] = r_d:32
                    t1 = 0
                    mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                    mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                    movi @t1, 65536                         // 64 KiB stack for deep TLS 1.3 X.509/RSA verification
                    mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                    t1 = 0
                    mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                    mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                    mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                    mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                    mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                    a0 = sc.SYS_PROC_SPAWN
                    addr @t0, k_agent_job_h
                    a1 = mem64[t0]
                    addr @t0, k_agent_img_h
                    a2 = mem64[t0]
                    addr @a3, desc_buf
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        addr @t0, k_agent_proc_h
                        mem64[t0] = r0
                        addr @t0, k_agent_sh
                        mem64[t0] = r_b
                        addr @t0, k_net_a_cli
                        t1 = 0
                        mem64[t0] = t1                      // moved into agent Slot 4
                        addr @t0, k_ent_vmo_h
                        mem64[t0] = t1                      // moved into agent Slot 5
                        addr @a0, msg_k_agent
                        invoke log_cstr
                    else
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_b
                        invoke usys.u_syscall5
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := r_c
                        invoke usys.u_syscall5
                        addr @a0, k_net_a_cli
                        invoke overseer_close_h
                        addr @a0, k_ent_vmo_h
                        invoke overseer_close_h
                        addr @a0, k_agent_job_h
                        addr @a1, k_agent_proc_h
                        invoke overseer_kill_job
                    end
                else
                    // No agent.gex -> close unused net_a_cli if netd was spawned
                    addr @a0, k_net_a_cli
                    invoke overseer_close_h
                end
            .agent_done:

                // 0b. If DEV_KIND_DISPLAY & fbterm.gex are available, spawn graphical fbterm.gex console bridge!
                addr @t0, k_fbterm_img_h
                t1 = mem64[t0]
                if t1 ~= 0 then
                    addr @t0, k_disp_dev_h
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        a0 = sc.SYS_STREAM_CREATE
                        movi @a1, H_ROOT_JOB
                        movi @a2, 65536
                        a3 = 0
                        addr @a4, m5_ends
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .fbterm_done
                        end
                        addr @t0, m5_ends
                        r_b = mem64[t0 + 0]                 // fbterm_shell_end -> Slot 5 of fbterm
                        r_c = mem64[t0 + 8]                 // shell_console_end -> Slot 4 of shell

                        a0 = sc.SYS_JOB_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            goto .fbterm_done
                        end
                        addr @t0, k_fbterm_job_h
                        mem64[t0] = r0

                        movi @a0, 41943040                  // 40..512 MiB RAM-scaled cap for screen.gex (1080p..5K)
                        a1 = 2
                        movi @a2, 536870912
                        invoke supervisor_scale_quota
                        addr @t0, quota_buf
                        mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                        t1 = 100
                        mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                        t1 = 96
                        mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                        t1 = 0
                        mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                        mem64[t0 + st.JobQuotaDesc.flags] = t1
                        a0 = sc.SYS_JOB_SET_QUOTA
                        addr @t0, k_fbterm_job_h
                        a1 = mem64[t0]
                        addr @a2, quota_buf
                        invoke usys.u_syscall5

                        // Grants for fbterm.gex: Slot 3 = k_disp_dev_h (DUP), Slot 4 = H_CONSOLE (DUP), Slot 5 = r_b (MOVE)
                        addr @t0, grants_buf
                        addr @a0, k_disp_dev_h
                        t1 = mem64[a0]
                        mem64[t0 + st.HandleGrant.src_handle] = t1
                        t1 = 3
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = 0                              // GRANT_DUP
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        movi @t1, H_CONSOLE
                        mem64[t0 + st.HandleGrant.src_handle] = t1
                        t1 = 4
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = 0                              // GRANT_DUP
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        t0 += st.HandleGrant.SIZE
                        mem64[t0 + st.HandleGrant.src_handle] = r_b
                        t1 = 5
                        mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                        movi @t1, typ.RIGHT_ALL
                        mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                        t1 = st.GRANT_MOVE
                        mem32[t0 + st.HandleGrant.flags] = t1:32
                        t1 = 0
                        mem32[t0 + st.HandleGrant.pad] = t1:32

                        // Optional Slot 6 = k_in_dev_h (DEV_KIND_INPUT, GRANT_DUP) for physical keyboard+pointer input!
                        r_d = 3
                        addr @a0, k_in_dev_h
                        t1 = mem64[a0]
                        if t1 ~= 0 then
                            t0 += st.HandleGrant.SIZE
                            mem64[t0 + st.HandleGrant.src_handle] = t1
                            t1 = 6
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_ALL
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = 0                          // GRANT_DUP
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        // Slot 7 (H_FB_SUP) = private supervisor->screen ChannelEnd for launching GUI apps!
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, H_ROOT_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, k_h_tx
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @a0, k_h_tx
                            t1 = mem64[a0 + 0]
                            addr @a1, k_screen_ctl_h
                            mem64[a1] = t1
                            t0 := r_d
                            movi @t1, st.HandleGrant.SIZE
                            t0 *= t1
                            addr @t1, grants_buf
                            t0 += t1
                            addr @a0, k_h_tx
                            t1 = mem64[a0 + 8]              // screen end -> Slot 7 (GRANT_MOVE)
                            mem64[t0 + st.HandleGrant.src_handle] = t1
                            t1 = 7
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_ALL
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = st.GRANT_MOVE
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        // Optional Slot 8 (H_FB_ASSETS) = Read-Only desktop.grd VMO (IBM Plex TTFs + WhiteSur PNGs + Frost Icons)!
                        addr @a0, str_desk_grd
                        invoke overseer_load_initrd_data_vmo
                        if r0 ~= 0 then
                            t0 := r_d
                            movi @t1, st.HandleGrant.SIZE
                            t0 *= t1
                            addr @t1, grants_buf
                            t0 += t1
                            mem64[t0 + st.HandleGrant.src_handle] = r0
                            t1 = 8
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = st.GRANT_MOVE
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        // Optional Slot 9 (H_FB_FULL_ICONS) = Read-Only full 6,758-ID WhiteSur+McMojave GVP1 pack from GFS!
                        invoke overseer_load_gfs_icon_pack
                        if r0 ~= 0 then
                            t0 := r_d
                            movi @t1, st.HandleGrant.SIZE
                            t0 *= t1
                            addr @t1, grants_buf
                            t0 += t1
                            mem64[t0 + st.HandleGrant.src_handle] = r0
                            t1 = 9
                            mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                            movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                            mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                            t1 = st.GRANT_MOVE
                            mem32[t0 + st.HandleGrant.flags] = t1:32
                            t1 = 0
                            mem32[t0 + st.HandleGrant.pad] = t1:32
                            r_d += 1
                        end

                        addr @t0, desc_buf
                        addr @t1, grants_buf
                        mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                        mem32[t0 + st.ProcSpawnDesc.grants_len] = r_d:32
                        t1 = 0
                        mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                        mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                        movi @t1, 32768
                        mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                        t1 = 0
                        mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                        mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                        mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                        mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                        mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                        a0 = sc.SYS_PROC_SPAWN
                        addr @t0, k_fbterm_job_h
                        a1 = mem64[t0]
                        addr @t0, k_fbterm_img_h
                        a2 = mem64[t0]
                        addr @a3, desc_buf
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, k_fbterm_proc_h
                            mem64[t0] = r0
                            addr @t0, k_fb_sh_con
                            mem64[t0] = r_c
                            addr @a0, msg_k_fbterm
                            invoke log_cstr
                        else
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_b
                            invoke usys.u_syscall5
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 := r_c
                            invoke usys.u_syscall5
                            addr @a0, k_fbterm_job_h
                            addr @a1, k_fbterm_proc_h
                            invoke overseer_kill_job
                        end
                    end
                end
            .fbterm_done:

                // 1. Bounded child Job for shell.gex (48 MiB memory quota for 4 panes + Kahlua VM!)
                a0 = sc.SYS_JOB_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    invoke overseer_kill_all_jobs
                    goto .sup_exit
                end
                addr @t0, k_job_h
                mem64[t0] = r0

                movi @a0, 50331648                          // 48..512 MiB RAM-scaled cap for shell.gex
                a1 = 3
                movi @a2, 536870912
                invoke supervisor_scale_quota
                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = r0
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                t1 = 96
                mem32[t0 + st.JobQuotaDesc.max_handles] = t1:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1
                a0 = sc.SYS_JOB_SET_QUOTA
                addr @t0, k_job_h
                a1 = mem64[t0]
                addr @a2, quota_buf
                invoke usys.u_syscall5

                // 2. Control ChannelEnd pair: [overseer_ctl, shell_ctl]
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, H_ROOT_JOB
                a2 = 8
                a3 = 0
                addr @a4, m5_ends
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    invoke overseer_kill_all_jobs
                    goto .sup_exit
                end
                addr @t0, m5_ends
                r_b = mem64[t0 + 0]                         // overseer_ctl
                r_c = mem64[t0 + 8]                         // shell_ctl -> GRANT_MOVE to Slot 3!
                addr @t0, k_ctl_h
                mem64[t0] = r_b

                // 3. Pre-wire HandleGrant[2..6]:
                //    Slot 3 = shell_ctl    (GRANT_MOVE)
                //    Slot 4 = H_CONSOLE    (GRANT_DUP)
                //    Slot 5 = ag_cli       (GRANT_MOVE, optional)
                //    Slot 6 = net_s_cli    (GRANT_MOVE, optional)
                //    Slot 7 = k_gfs_root_h (GRANT_DUP, optional GFS root DirHandle)
                //    Slot 8 = k_init_lua_h (GRANT_DUP, optional initrd init.lua RO VMO)
                addr @t0, grants_buf
                mem64[t0 + st.HandleGrant.src_handle] = r_c
                t1 = 3
                mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                movi @t1, typ.RIGHT_ALL
                mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                t1 = st.GRANT_MOVE
                mem32[t0 + st.HandleGrant.flags] = t1:32
                t1 = 0
                mem32[t0 + st.HandleGrant.pad] = t1:32

                t0 += st.HandleGrant.SIZE
                addr @a0, k_fb_sh_con
                t1 = mem64[a0]
                if t1 ~= 0 then
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    t1 = 4
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    addr @a0, k_fb_sh_con
                    mem64[a0] = t1                          // moved into shell Slot 4!
                else
                    movi @t1, H_CONSOLE
                    mem64[t0 + st.HandleGrant.src_handle] = t1
                    t1 = 4
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_DUP | typ.RIGHT_INSPECT
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                                  // dup so overseer retains H_CONSOLE!
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                end

                r_d = 2
                addr @a0, k_agent_sh
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 5
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @a0, k_net_s_cli
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 6
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_ALL
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = st.GRANT_MOVE
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    t1 = 0
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @a0, k_gfs_root_h
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 7
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_FLUSH | typ.RIGHT_INSPECT | typ.RIGHT_WAIT
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                                  // GRANT_DUP (overseer retains k_gfs_root_h across respawns!)
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @a0, k_init_lua_h
                a1 = mem64[a0]
                if a1 ~= 0 then
                    t0 += st.HandleGrant.SIZE
                    mem64[t0 + st.HandleGrant.src_handle] = a1
                    t1 = 8
                    mem32[t0 + st.HandleGrant.dst_slot] = t1:32
                    movi @t1, typ.RIGHT_READ | typ.RIGHT_MAP
                    mem32[t0 + st.HandleGrant.rights_mask] = t1:32
                    t1 = 0                                  // GRANT_DUP (overseer retains k_init_lua_h across respawns!)
                    mem32[t0 + st.HandleGrant.flags] = t1:32
                    mem32[t0 + st.HandleGrant.pad] = t1:32
                    r_d += 1
                end

                addr @t0, desc_buf
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.grants_len] = r_d:32
                t1 = 0
                mem32[t0 + st.ProcSpawnDesc.flags] = t1:32
                addr @a0, k_restarts
                t1 = mem64[a0]                              // Safe-mode restart count (>=2 skips init.lua!)
                mem64[t0 + st.ProcSpawnDesc.entry_arg] = t1
                movi @t1, 32768                             // 32 KiB stack for Kahlua + mux!
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1
                t1 = 0
                mem64[t0 + st.ProcSpawnDesc.bootstrap_vmo] = t1
                mem64[t0 + st.ProcSpawnDesc.exception_port] = t1
                mem64[t0 + st.ProcSpawnDesc.name_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.name_len] = t1:32
                mem32[t0 + st.ProcSpawnDesc.pad] = t1:32

                a0 = sc.SYS_PROC_SPAWN
                addr @t0, k_job_h
                a1 = mem64[t0]
                movi @a2, H_CHECK_IMG                       // Slot 3 = shell.gex!
                addr @a3, desc_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := r_c
                    invoke usys.u_syscall5
                    invoke overseer_kill_all_jobs
                    goto .sup_exit
                end
                addr @t0, k_proc_h
                mem64[t0] = r0
                t1 = 0
                addr @t0, k_agent_sh
                mem64[t0] = t1                              // moved into shell Slot 5
                addr @t0, k_net_s_cli
                mem64[t0] = t1                              // moved into shell Slot 6

                // Bind shell_proc (key=1) & overseer_ctl (key=2) onto overseer's single Port!
                a0 = sc.SYS_PORT_BIND
                a1 := pt_h
                addr @t0, k_proc_h
                a2 = mem64[t0]
                a3 = ipc.SIG_PROC_TERMINATED
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5

                a0 = sc.SYS_PORT_BIND
                a1 := pt_h
                addr @t0, k_ctl_h
                a2 = mem64[t0]
                a3 = ipc.SIG_READABLE
                a4 = 2
                a5 = 0
                invoke usys.u_syscall5

                // Push /icons.toml from GFS (if present) & bind k_screen_ctl_h (key=3) for live ledger saves!
                addr @t0, k_screen_ctl_h
                a2 = mem64[t0]
                if a2 ~= 0 then
                    invoke overseer_push_icons_toml
                    a0 = sc.SYS_PORT_BIND
                    a1 := pt_h
                    addr @t0, k_screen_ctl_h
                    a2 = mem64[t0]
                    a3 = ipc.SIG_READABLE
                    a4 = 3
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // --- Single-Port Supervision Event Loop ---
            .sup_loop:
                a0 = sc.SYS_PORT_WAIT
                a1 := pt_h
                addr @a2, m5_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .sup_loop
                end
                addr @t0, m5_ev_buf
                r_d = mem64[t0 + ipc.PortEvent.user_key]

                if r_d == 3 then
                    invoke overseer_handle_screen_ctl
                    if r0 ~= 0 then
                        invoke overseer_kill_all_jobs
                        addr @a0, msg_k_poff
                        invoke log_cstr
                        goto .sup_exit
                    end
                    goto .sup_loop
                end

                if r_d == 2 then
                    // Drain exact control verbs on overseer_ctl!
                .drain_ctl:
                    addr @t0, k_chan_desc
                    addr @t1, k_msg_buf
                    mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = t1
                    t1 = 248
                    mem32[t0 + ipc.ChanMsgDesc.bytes_len] = t1:32
                    addr @t1, k_h_rx
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    t1 = 8
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = t1:32
                    t1 = 0
                    mem32[t0 + ipc.ChanMsgDesc.flags] = t1:32
                    mem32[t0 + ipc.ChanMsgDesc.pad] = t1:32

                    a0 = sc.SYS_CHAN_RECV
                    addr @t0, k_ctl_h
                    a1 = mem64[t0]
                    addr @a2, k_chan_desc
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .sup_loop
                    end

                    // Mask low 32 bits for byte count (clamped to < buf_cap) & extract handle count!
                    r_e := r0
                    movi @t1, 0xffffffff
                    r_e &= t1
                    if r_e >u 248 then
                        r_e = 248
                    end
                    r_b := r0
                    r_b >>= 32
                    if r_b >u 8 then
                        r_b = 8
                    end

                    // NUL-terminate received verb safely inside k_msg_buf[0..127]
                    addr @t0, k_msg_buf
                    t1 = 0
                    mem8[t0 + r_e] = t1

                    // 0. Check for "spawn " (6-byte prefix) BEFORE closing received handles!
                    r_c = 0
                    if r_e >=u 6 then
                        addr @a0, k_msg_buf
                        a1 = 6
                        addr @a2, str_verb_spawn_pfx
                        invoke overseer_streq
                        r_c := r0
                    end
                    if r_c ~= 0 then
                        a0 := r_e
                        a1 := r_b
                        invoke overseer_handle_spawn
                        goto .drain_ctl
                    end

                    // 0b. Check for "open " (5-byte prefix) — graphical app launcher!
                    r_c = 0
                    if r_e >=u 6 then
                        addr @a0, k_msg_buf
                        a1 = 5
                        addr @a2, str_verb_open_pfx
                        invoke overseer_streq
                        r_c := r0
                    end
                    if r_c ~= 0 then
                        a0 := r_e
                        a1 = 0
                        invoke overseer_handle_open_gui
                        goto .drain_ctl
                    end

                    // For any command OTHER than "spawn ...", close ALL unexpected received handles immediately!
                    r_c = 0
                    while r_c <u r_b do
                        addr @t0, k_h_rx
                        t1 = r_c
                        t1 <<= 3
                        a1 = mem64[t0 + t1]
                        if a1 ~= 0 then
                            a0 = sc.SYS_HANDLE_CLOSE
                            invoke usys.u_syscall5
                        end
                        r_c += 1
                    end

                    // 1. Exact match "status" (6 bytes)
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_status
                    invoke overseer_streq
                    if r0 ~= 0 then
                        // Build "pid1=overseer shell=ready restarts=<N>\n"
                        addr @a0, msg_k_st_pre
                        addr @a1, k_rep_buf
                        r_c = 0
                        while r_c <u 64 do
                            t1 = mem8[a0 + r_c]
                            if t1 == 0 then
                                break
                            end
                            mem8[a1 + r_c] = t1
                            r_c += 1
                        end
                        addr @t0, k_restarts
                        a0 = mem64[t0]
                        addr @a1, k_rep_buf
                        a1 += r_c
                        invoke overseer_fmt_u64
                        r_c += r0
                        addr @a1, k_rep_buf
                        t1 = 10
                        mem8[a1 + r_c] = t1
                        r_c += 1
                        t1 = 0
                        mem8[a1 + r_c] = t1
                        addr @a0, k_rep_buf
                        a1 = 0
                        a2 = 0
                        invoke overseer_send_reply
                        goto .drain_ctl
                    end

                    // 2. Exact match "power off" or "halt" -> kill ALL active session Jobs & exit cleanly!
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_poff
                    invoke overseer_streq
                    if r0 == 0 then
                        addr @a0, k_msg_buf
                        a1 := r_e
                        addr @a2, str_verb_halt
                        invoke overseer_streq
                    end
                    if r0 ~= 0 then
                        invoke overseer_kill_all_jobs
                        addr @a0, msg_k_poff
                        invoke log_cstr
                        goto .sup_exit
                    end

                    // 3. Exact match "ask rng" -> check RNG availability (NEVER grant raw blk!)
                    addr @a0, k_msg_buf
                    a1 := r_e
                    addr @a2, str_verb_askrng
                    invoke overseer_streq
                    if r0 ~= 0 then
                        a0 = sc.SYS_DEV_OPEN
                        a1 = devt.DEV_KIND_RNG
                        a2 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            r_c := r0
                            addr @a0, msg_k_ok_rng
                            a1 := r_c
                            a2 = 0
                            invoke overseer_send_reply
                            if r0 ~= err.OK then
                                a0 = sc.SYS_HANDLE_CLOSE
                                a1 := r_c
                                invoke usys.u_syscall5
                            end
                        else
                            addr @a0, msg_k_unavail
                            a1 = 0
                            a2 = 0
                            invoke overseer_send_reply
                        end
                        goto .drain_ctl
                    end

                    // 4. Anything else -> reply "unknown\n"
                    addr @a0, msg_k_unknown
                    a1 = 0
                    a2 = 0
                    invoke overseer_send_reply
                    goto .drain_ctl
                end

                if r_d == 1 then
                    // Shell exited or crashed — inspect immutable 64B FaultRecord!
                    a0 = sc.SYS_PROC_FAULT_INFO
                    addr @t0, k_proc_h
                    a1 = mem64[t0]
                    addr @a2, frec1_buf
                    invoke usys.u_syscall5

                    // Clean up ALL session Jobs & handles before deciding exit vs respawn
                    invoke overseer_kill_all_jobs

                    addr @t0, frec1_buf
                    t1:32 = mem32[t0 + tt.FaultRecord.reason]
                    if t1:32 == tt.FAULT_NONE then
                        t1:32 = mem32[t0 + tt.FaultRecord.exit_status]
                        if t1:32 == 0 then
                            addr @a0, msg_k_clean
                            invoke log_cstr
                            goto .sup_exit
                        end
                    end
                    addr @a0, msg_k_crash
                    invoke log_cstr
                    addr @t0, k_restarts
                    t1 = mem64[t0]
                    t1 += 1
                    mem64[t0] = t1

                    // Remount GFS before respawning shell.gex to clear any orphaned half-staged transactions.
                    // Note: DEV_OP_GFS_REMOUNT returns (recovered_gen, err) and preserves k_gfs_root_h
                    // (pinned root DirHandle ino=1) while reloading committed disk state & aborting stale txs.
                    addr @t0, k_blk_dev_h
                    a1 = mem64[t0]
                    if a1 ~= 0 then
                        addr @t0, k_gfs_root_h
                        t1 = mem64[t0]
                        if t1 ~= 0 then
                            a0 = sc.SYS_DEV_CONTROL
                            a2 = devt.DEV_OP_GFS_REMOUNT
                            a3 = 0
                            a4 = 0
                            invoke usys.u_syscall5
                            if r1 ~= err.OK then
                                addr @a0, k_gfs_root_h
                                invoke overseer_close_h
                            end
                        end
                    end
                    goto .spawn_shell
                end
                goto .sup_loop

            .sup_exit:
            end
            ret
        end

emit usys.text
end
