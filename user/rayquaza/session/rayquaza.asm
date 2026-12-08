// user/rayquaza/session/rayquaza.asm — Rayquaza Desktop Session Coordinator (`rayquaza.gex`)
// Normative Spec: docs/spec/14-rayquaza-architecture.md §2, §5, §6
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X GEX_KIND_USER, 0% Idle CPU Single-Port Loop.
//
// Strict Single Responsibility (Anti-Systemd):
//   Runs in its own isolated child Job spawned by PID 1 `overseer.gex`.
//   Coordinates ONLY the graphical session:
//     - Carves/shares immutable RO VmObjs for fonts.gfnt, icons.gvp, rayquaza.grd, and sealed exec milotic.gex
//     - Spawns porygon.gex, wingull.gex, pelipper.gex, and optional Terminal.app in isolated child Jobs
//     - Loads & persists /settings/desktop.toml via std/toml.asm (zero custom config parsers!)
//     - Launches /apps/*.app GRD1 bundles (both runtime="gex" and isolated runtime="kahlua" on shared milotic.gex)
//       with strict least-privilege capability slots (Slots 3..6 + explicit app.toml Slot 7 grants only)
//     - Handles SHELL_POWER_OFF by killing session child Jobs cleanly and sending "power off" to overseer.gex
//
// Pre-Wired Handles (from overseer.gex):
//   Slot 0..2: Self Proc / Self VmSpace / Self Job
//   Slot 3:    HANDLE_DISPLAY      (DEV_KIND_DISPLAY)
//   Slot 4:    HANDLE_INPUT        (optional DEV_KIND_INPUT)
//   Slot 5:    HANDLE_INITRD       (RO initrd GRD1 VmObj)
//   Slot 6:    HANDLE_GFS_ROOT     (optional GFS root Dir handle)
//   Slot 7:    HANDLE_SHELL_IO     (optional ByteStream console bridge for Terminal.app)
//   Slot 8:    HANDLE_OVERSEER_CTL (ChannelEnd to overseer.gex — ONLY for "power off")
//   Slot 9:    HANDLE_SERIAL       (optional serial log ByteStream)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/syspage.asm" as spg
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/abi/gex.asm" as gex_abi
import "std/toml.asm" as toml
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/rayquaza/protocol.asm" as proto
import "user/rayquaza/session/session_core.asm" as core

if_arch x86
    bits 64
end

export _start

// ============================================================================
// Pre-Wired Handle Slots & Port Keys
// ============================================================================

HANDLE_SELF_PROC    = (1 << 16) | 0
HANDLE_SELF_SPACE   = (1 << 16) | 1
HANDLE_SELF_JOB     = (1 << 16) | 2
HANDLE_DISPLAY      = (1 << 16) | 3
HANDLE_INPUT        = (1 << 16) | 4
HANDLE_INITRD       = (1 << 16) | 5
HANDLE_GFS_ROOT     = (1 << 16) | 6
HANDLE_SHELL_IO     = (1 << 16) | 7
HANDLE_OVERSEER_CTL = (1 << 16) | 8
HANDLE_SERIAL       = (1 << 16) | 9

KEY_PORYGON_CTL     = 1
KEY_WINGULL_CTL     = 2
KEY_PELIPPER_CTL    = 3
KEY_SETTINGS_BASE   = 0x100

MAX_APP_JOBS        = 32
MAX_SETTINGS_CHANS  = 8

// ============================================================================
// Session Coordinator State
// ============================================================================

struct SessionState, layout=c
    port_h:            u64      // +0x000 master session Port
    fs_port_h:         u64      // +0x008 private GFS CoW commit Port
    initrd_va:         u64      // +0x010 mapped RO initrd GRD1 VA
    initrd_bytes:      u64      // +0x018 initrd total byte length
    assets_vmo:        u64      // +0x020 rayquaza.grd RO VmObj (or HANDLE_INITRD fallback)
    assets_va:         u64      // +0x028 mapped RO rayquaza.grd VA (0 if using initrd)
    assets_bytes:      u64      // +0x030 rayquaza.grd byte length
    fonts_vmo:         u64      // +0x038 shared RO VmObj of fonts.gfnt
    icons_vmo:         u64      // +0x040 shared RO VmObj of icons.gvp / core_icons.gvp
    milotic_vmo:       u64      // +0x048 shared sealed exec VmObj of milotic.gex
    porygon_job:       u64      // +0x050 Porygon child Job
    porygon_ctl:       u64      // +0x058 Rayquaza <-> Porygon privileged ShellControl channel
    wingull_job:       u64      // +0x060 Wingull child Job
    wingull_ctl:       u64      // +0x068 Rayquaza <-> Wingull shell channel
    pelipper_job:      u64      // +0x070 Pelipper child Job
    pelipper_ctl:      u64      // +0x078 Rayquaza <-> Pelipper shell channel
    has_input:         u32      // +0x080
    has_gfs:           u32      // +0x084
    has_shell_io:      u32      // +0x088
    has_overseer_ctl:  u32      // +0x08C
    has_serial:        u32      // +0x090
    serial_can_dup:    u32      // +0x094 1 if HANDLE_SERIAL has RIGHT_DUP | RIGHT_TRANSFER
    assets_owned:      u32      // +0x098 1 if assets_vmo is a carved VMO, 0 if HANDLE_INITRD
    should_exit:       u32      // +0x09C
end
assert SessionState.SIZE == 0xA0
assert SessionState.ALIGN == 8

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    str_boot:           byte "[rayquaza] starting session\n", 0
    str_ready:          byte "[rayquaza] desktop session online\n", 0
    str_err_initrd:     byte "[rayquaza] ERROR: failed to map initrd\n", 0
    str_err_porygon:    byte "[rayquaza] ERROR: failed to spawn porygon\n", 0
    str_launch_pfx:     byte "[rayquaza] launching ", 0
    str_launch_fail:    byte "[rayquaza] launch failed\n", 0
    str_poweroff:       byte "[rayquaza] shutting down desktop session\n", 0
    str_verb_poff:      byte "power off", 0
    str_nl:             byte "\n", 0

    str_porygon_gex:    byte "porygon.gex", 0
    str_wingull_gex:    byte "wingull.gex", 0
    str_pelipper_gex:   byte "pelipper.gex", 0
    str_milotic_gex:    byte "milotic.gex", 0
    str_terminal_gex:   byte "terminal.gex", 0
    str_terminal_app:   byte "/apps/Terminal.app", 0
    str_rayquaza_grd:   byte "rayquaza.grd", 0
    str_fonts_gfnt:     byte "fonts.gfnt", 0
    str_icons_gvp:      byte "icons.gvp", 0
    str_core_icons:     byte "core_icons.gvp", 0
    str_app_toml:       byte "app.toml", 0
    str_settings_dir:   byte "settings", 0
    str_desktop_toml:   byte "desktop.toml", 0
    str_desktop_path:   byte "settings/desktop.toml", 0

    emit math.rodata
    emit color.rodata
    emit core.rodata
end

// ============================================================================
// Zero-Initialized BSS State
// ============================================================================

region bss, write, nobits, align=16
    sst:            reserve u8[SessionState.SIZE]
    desktop_cfg:    reserve u8[core.DesktopConfig.SIZE]
    manifest_buf:   reserve u8[core.AppManifest.SIZE]
    grd_slice:      reserve u8[core.GrdSlice.SIZE]
    app_jobs:       reserve u64[MAX_APP_JOBS]
    app_procs:      reserve u64[MAX_APP_JOBS]
    settings_chans: reserve u64[MAX_SETTINGS_CHANS]

    quota_buf:      reserve u8[st.JobQuotaDesc.SIZE]
    spawn_desc:     reserve u8[st.ProcSpawnDesc.SIZE]
    grants_buf:     reserve u8[8 * st.HandleGrant.SIZE]
    chan_ends:      reserve u64[2]
    chan_desc:      reserve u8[ipc.ChanMsgDesc.SIZE]
    chan_grant:     reserve u8[st.HandleGrant.SIZE]
    fstat_buf:      reserve u8[devt.FileStat.SIZE]
    txop_buf:       reserve u8[devt.FsTxOp.SIZE]
    fs_ev_buf:      reserve u8[ipc.PortEvent.SIZE]
    toml_out_buf:   reserve u8[256]

    rel_path_buf:   reserve u8[64]
    base_name_buf:  reserve u8[48]
    port_evs:       reserve u8[16 * ipc.PortEvent.SIZE]
    rx_msg_buf:     reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle_buf:  reserve u64
    tx_msg_buf:     reserve u8[64]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // log_bytes(ptr, len) — writes to optional HANDLE_SERIAL (Slot 9)
    align 4
    log_bytes:
        do
            let p @ abi.s0, n @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            addr @t0, sst
            t0:32 = mem32[t0 + SessionState.has_serial]
            if t0:32 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                p := a0
                n := a1
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, HANDLE_SERIAL
                a2 := p
                a3 := n
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // log_cstr(cstr)
    align 4
    log_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            a1 = 0
            while a1 <u 256 do
                t0 = mem8[a0 + a1]
                if t0 == 0 then
                    break
                end
                a1 += 1
            end
            tail_invoke log_bytes
        end

    // close_if_nonzero(handle)
    align 4
    close_if_nonzero:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            if a0 == 0 then
                ret
            end
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_CLOSE
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // unmap_and_close(vmo_h, va, bytes)
    align 4
    unmap_and_close:
        do
            let vh @ abi.s0, va @ abi.s1, nb @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                va := a1
                nb := a2
                if va ~= 0 then
                    if nb ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, HANDLE_SELF_SPACE
                        a2 := va
                        a3 := nb
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                a0 := vh
                invoke close_if_nonzero
            end
            ret
        end

    // scale_quota(min_bytes, ram_shift, max_bytes) -> ret0=page-aligned quota
    align 4
    scale_quota:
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

    // create_bounded_job(mem_limit, max_handles) -> ret0 = job_h (0 on fail)
    align 4
    create_bounded_job:
        do
            let mlim @ abi.s0, mhan @ abi.s1, jh @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                mlim := a0
                mhan := a1
                a0 = sc.SYS_JOB_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                jh := r0

                addr @t0, quota_buf
                mem64[t0 + st.JobQuotaDesc.mem_limit] = mlim
                t1 = 100
                mem32[t0 + st.JobQuotaDesc.cpu_weight] = t1:32
                mem32[t0 + st.JobQuotaDesc.max_handles] = mhan:32
                t1 = 0
                mem64[t0 + st.JobQuotaDesc.cpu_mask] = t1
                mem64[t0 + st.JobQuotaDesc.flags] = t1

                a0 = sc.SYS_JOB_SET_QUOTA
                a1 := jh
                addr @a2, quota_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := jh
            .done:
            end
            ret
        end

    // send_chan_msg(chan_h, bytes_ptr, bytes_len, opt_move_handle) -> ret0 = err
    align 4
    send_chan_msg:
        do
            let chan @ abi.s0, msg_p @ abi.s1, msg_len @ abi.s2, move_h @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                chan := a0
                msg_p := a1
                msg_len := a2
                move_h := a3

                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = msg_p
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = msg_len:32
                if move_h ~= 0 then
                    addr @t1, chan_grant
                    mem64[t1 + st.HandleGrant.src_handle] = move_h
                    a0 = 0
                    mem32[t1 + st.HandleGrant.dst_slot] = a0:32
                    movi @a0, typ.RIGHT_ALL
                    mem32[t1 + st.HandleGrant.rights_mask] = a0:32
                    a0 = st.GRANT_MOVE
                    mem32[t1 + st.HandleGrant.flags] = a0:32
                    a0 = 0
                    mem32[t1 + st.HandleGrant.pad] = a0:32
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = t1
                    a0 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                else
                    a0 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                end
                a0 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := chan
                addr @a2, chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // recv_chan_msg(chan_h, out_ptr, out_cap, out_h_ptr) -> (ret0 = bytes_read, ret1 = err)
    align 4
    recv_chan_msg:
        do
            let chan @ abi.s0, out_p @ abi.s1, out_cap @ abi.s2, h_ptr @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                chan := a0
                out_p := a1
                out_cap := a2
                h_ptr := a3

                addr @t0, chan_desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = out_p
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = out_cap:32
                if h_ptr ~= 0 then
                    a0 = 0
                    mem64[h_ptr] = a0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = h_ptr
                    a0 = 1
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                else
                    a0 = 0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                    mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                end
                a0 = 0
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_RECV
                a1 := chan
                addr @a2, chan_desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, 0xFFFFFFFF
                r0 &= t0
            end
            ret
        end

    // register_porygon_client(porygon_end_h) -> ret0 = err (moves porygon_end_h to Porygon via SHELL_ADD_CLIENT!)
    align 4
    register_porygon_client:
        do
            let end_h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                end_h := a0
                addr @t0, tx_msg_buf
                t1 = proto.SHELL_ADD_CLIENT
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32

                addr @t1, sst
                a0 = mem64[t1 + SessionState.porygon_ctl]
                a1 := t0
                a2 = proto.Header.SIZE
                a3 := end_h
                invoke send_chan_msg
            end
            ret
        end

    // create_vmo_from_bytes(src_ptr, src_len, seal_exec) -> ret0 = vmo_h (0 on fail)
    align 4
    create_vmo_from_bytes:
        do
            let src_p @ abi.s0, src_l @ abi.s1, do_seal @ abi.s2, psz @ abi.s3, vh @ abi.s4, dst_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                src_p := a0
                src_l := a1
                do_seal := a2
                vh = 0
                dst_va = 0

                if do_seal ~= 0 then
                    // Validate GEX1 magic & minimum header size before allocating exec VMO
                    if src_l <u gex_abi.GexHeader.SIZE then
                        goto .fail
                    end
                    t0:32 = mem32[src_p + gex_abi.GexHeader.magic]
                    movi @t1, gex_abi.GEX_MAGIC
                    if t0:32 ~= t1:32 then
                        goto .fail
                    end
                end

                psz := src_l
                psz += 4095
                movi @t0, typ.PAGE_MASK
                psz &= t0

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 := psz
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                vh := r0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := psz
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                dst_va := r0

                // Copy bytes (8-byte chunks + tail)
                a0 = 0
                t1 := src_l
                t1 &= ~7
                while a0 <u t1 do
                    t0 = mem64[src_p + a0]
                    mem64[dst_va + a0] = t0
                    a0 += 8
                end
                while a0 <u src_l do
                    t0 = mem8[src_p + a0]
                    mem8[dst_va + a0] = t0
                    a0 += 1
                end

                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 := dst_va
                a3 := psz
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                dst_va = 0

                if do_seal ~= 0 then
                    a0 = sc.SYS_VMOBJ_SEAL_EXEC
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .fail
                    end
                end

                r0 := vh
                goto .done
            .fail:
                a0 := vh
                a1 := dst_va
                a2 := psz
                invoke unmap_and_close
                r0 = 0
            .done:
            end
            ret
        end

    // load_vmo_from_grd(archive_va, archive_len, name_cstr, seal_exec) -> ret0 = vmo_h (0 if not found)
    align 4
    load_vmo_from_grd:
        do
            let ava @ abi.s0, alen @ abi.s1, seal @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            if a0 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                ava := a0
                alen := a1
                seal := a3

                // Compute C-string length of a2
                a3 = 0
                while a3 <u 32 do
                    t0 = mem8[a2 + a3]
                    if t0 == 0 then
                        break
                    end
                    a3 += 1
                end

                a0 := ava
                a1 := alen
                addr @a4, grd_slice
                invoke core.grd1_find
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                addr @t0, grd_slice
                a0 = mem64[t0 + core.GrdSlice.data_off]
                a0 += ava
                a1 = mem64[t0 + core.GrdSlice.data_size]
                a2 := seal
                invoke create_vmo_from_bytes
            .done:
            end
            ret
        end

    // load_gfs_file_vmo(rel_ptr, rel_len) -> (ret0 = ro_vmo_h, ret1 = size_bytes)
    align 4
    load_gfs_file_vmo:
        do
            let fh @ abi.s0, fsz @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            addr @t0, sst
            t0:32 = mem32[t0 + SessionState.has_gfs]
            if t0:32 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                fh = 0
                fsz = 0
                a2 := a0
                a3 := a1
                a0 = sc.SYS_FILE_OPEN
                movi @a1, HANDLE_GFS_ROOT
                a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                fh := r0

                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, fstat_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, fstat_buf
                fsz = mem64[t0 + devt.FileStat.size_bytes]
                if fsz == 0 then
                    goto .fail
                end

                a0 = sc.SYS_FILE_AS_VMO
                a1 := fh
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                a0 := fh
                fh := r0                    // save vmo handle in fh
                invoke close_if_nonzero
                r0 := fh
                r1 := fsz
                goto .done
            .fail:
                a0 := fh
                invoke close_if_nonzero
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // map_grd1_vmo(vmo_h) -> (ret0 = va, ret1 = total_bytes)
    align 4
    map_grd1_vmo:
        do
            let vh @ abi.s0, va0 @ abi.s1, tot @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                va0 := r0

                t0:32 = mem32[va0 + st.Grd1Header.magic]
                movi @t1, st.GRD1_MAGIC
                if t0:32 ~= t1:32 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, HANDLE_SELF_SPACE
                    a2 := va0
                    movi @a3, typ.PAGE_SIZE
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .fail
                end
                tot = mem64[va0 + st.Grd1Header.total_bytes]
                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 := va0
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                if tot <u 32 then
                    goto .fail
                end
                a4 := tot
                a4 += 4095
                movi @t0, typ.PAGE_MASK
                a4 &= t0
                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                r1 := tot
                goto .done
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // send_appearance_to_porygon() — sends desktop_cfg as SHELL_SET_APPEARANCE
    align 4
    send_appearance_to_porygon:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, tx_msg_buf
                t1 = proto.SHELL_SET_APPEARANCE
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.AppearanceRequest.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32

                addr @a1, desktop_cfg
                t1:32 = mem32[a1 + core.DesktopConfig.theme]
                mem32[t0 + proto.AppearanceRequest.theme] = t1:32
                t1:32 = mem32[a1 + core.DesktopConfig.accent]
                mem32[t0 + proto.AppearanceRequest.accent] = t1:32
                t1:32 = mem32[a1 + core.DesktopConfig.scale_q16]
                mem32[t0 + proto.AppearanceRequest.scale_q16] = t1:32

                addr @t1, sst
                a0 = mem64[t1 + SessionState.porygon_ctl]
                a1 := t0
                a2 = proto.AppearanceRequest.SIZE
                a3 = 0
                invoke send_chan_msg
            end
            ret
        end

    // load_desktop_toml() — reads /settings/desktop.toml from GFS via std/toml.asm (no-op if absent)
    align 4
    load_desktop_toml:
        do
            let vh @ abi.s0, fsz @ abi.s1, va @ abi.s2, mlen @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vh = 0
                va = 0
                mlen = 0
                addr @a0, str_desktop_path
                a1 = 21
                invoke load_gfs_file_vmo
                if r0 == 0 then
                    goto .done
                end
                vh := r0
                fsz := r1
                mlen := fsz
                mlen += 4095
                movi @t0, typ.PAGE_MASK
                mlen &= t0

                movi @a0, HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := mlen
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 == err.OK then
                    va := r0
                    a0 := va
                    a1 := fsz
                    addr @a2, desktop_cfg
                    invoke core.parse_desktop_toml
                end
                a0 := vh
                a1 := va
                a2 := mlen
                invoke unmap_and_close
            .done:
            end
            ret
        end

    // gfs_commit_and_wait(dir_h, tx_id) -> ret0 = err
    align 4
    gfs_commit_and_wait:
        do
            let dir_h @ abi.s0, tx_id @ abi.s1, res_err @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dir_h := a0
                tx_id := a1
                a0 = sc.SYS_FS_TX_COMMIT
                a1 := dir_h
                a2 := tx_id
                addr @t0, sst
                a3 = mem64[t0 + SessionState.fs_port_h]
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_err := r1
                    a0 = sc.SYS_FS_TX_ABORT
                    a1 := dir_h
                    a2 := tx_id
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    r0 := res_err
                    goto .done
                end
                a0 = sc.SYS_PORT_WAIT
                addr @t0, sst
                a1 = mem64[t0 + SessionState.fs_port_h]
                addr @a2, fs_ev_buf
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            .done:
            end
            ret
        end

    // persist_desktop_toml() — atomically writes /settings/desktop.toml to GFS when mounted
    align 4
    persist_desktop_toml:
        do
            let sdir @ abi.s0, tx @ abi.s1, tlen @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.has_gfs]
            if t1:32 == 0 then
                ret
            end
            t1 = mem64[t0 + SessionState.fs_port_h]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                sdir = 0
                tx = 0

                // Format TOML text via core.format_desktop_toml
                addr @a0, desktop_cfg
                addr @a1, toml_out_buf
                a2 = 256
                invoke core.format_desktop_toml
                if r0 == 0 then
                    goto .done
                end
                tlen := r0

                // 1. Ensure /settings directory exists
                a0 = sc.SYS_DIR_OPEN
                movi @a1, HANDLE_GFS_ROOT
                addr @a2, str_settings_dir
                a3 = 8
                movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    // Create /settings directory in a CoW transaction
                    a0 = sc.SYS_FS_TX_BEGIN
                    movi @a1, HANDLE_GFS_ROOT
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .done
                    end
                    tx := r0

                    addr @t0, txop_buf
                    a0 = 0
                    t1 = 0
                    while a0 <u devt.FsTxOp.SIZE do
                        mem64[t0 + a0] = t1
                        a0 += 8
                    end
                    t1 = devt.FS_TX_OP_CREATE_DIR
                    mem32[t0 + devt.FsTxOp.opcode] = t1:32
                    addr @t1, str_settings_dir
                    mem64[t0 + devt.FsTxOp.path_ptr] = t1
                    t1 = 8
                    mem32[t0 + devt.FsTxOp.path_len] = t1:32

                    a0 = sc.SYS_FS_TX_STAGE
                    movi @a1, HANDLE_GFS_ROOT
                    a2 := tx
                    addr @a3, txop_buf
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        a0 = sc.SYS_FS_TX_ABORT
                        movi @a1, HANDLE_GFS_ROOT
                        a2 := tx
                        invoke usys.u_syscall5
                        goto .done
                    end
                    movi @a0, HANDLE_GFS_ROOT
                    a1 := tx
                    invoke gfs_commit_and_wait
                    if r0 ~= err.OK then
                        goto .done
                    end

                    a0 = sc.SYS_DIR_OPEN
                    movi @a1, HANDLE_GFS_ROOT
                    addr @a2, str_settings_dir
                    a3 = 8
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .done
                    end
                end
                sdir := r0

                // 2. Atomic CoW create/overwrite of desktop.toml inside settings/
                a0 = sc.SYS_FS_TX_BEGIN
                a1 := sdir
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .close_dir
                end
                tx := r0

                addr @t0, txop_buf
                a0 = 0
                t1 = 0
                while a0 <u devt.FsTxOp.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_desktop_toml
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 12
                mem32[t0 + devt.FsTxOp.path_len] = t1:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 := sdir
                a2 := tx
                addr @a3, txop_buf
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_EXISTS
                    if r1 ~= t0 then
                        goto .abort_tx
                    end
                end

                addr @t0, txop_buf
                a0 = 0
                t1 = 0
                while a0 <u devt.FsTxOp.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                addr @t1, str_desktop_toml
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = 12
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                addr @t1, toml_out_buf
                mem64[t0 + devt.FsTxOp.data_ptr] = t1
                mem32[t0 + devt.FsTxOp.data_len] = tlen:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 := sdir
                a2 := tx
                addr @a3, txop_buf
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .abort_tx
                end

                a0 := sdir
                a1 := tx
                invoke gfs_commit_and_wait
                goto .close_dir

            .abort_tx:
                a0 = sc.SYS_FS_TX_ABORT
                a1 := sdir
                a2 := tx
                invoke usys.u_syscall5
            .close_dir:
                a0 := sdir
                invoke close_if_nonzero
            .done:
            end
            ret
        end

    // fill_grant(dst_ptr, src_handle, dst_slot, rights_mask, flags)
    align 4
    fill_grant:
        do
            let dst @ abi.arg0, sh @ abi.arg1, slot @ abi.arg2, rights @ abi.arg3, fl @ abi.arg4
            let t0 @ abi.t0
            mem64[dst + st.HandleGrant.src_handle] = sh
            mem32[dst + st.HandleGrant.dst_slot] = slot:32
            mem32[dst + st.HandleGrant.rights_mask] = rights:32
            mem32[dst + st.HandleGrant.flags] = fl:32
            t0 = 0
            mem32[dst + st.HandleGrant.pad] = t0:32
            ret
        end

    // spawn_in_job(job_h, exec_vmo_h, grant_count) -> ret0 = proc_h (0 on fail)
    align 4
    spawn_in_job:
        do
            let jh @ abi.s0, evmo @ abi.s1, gcnt @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                jh := a0
                evmo := a1
                gcnt := a2

                addr @t0, spawn_desc
                a0 = 0
                t1 = 0
                while a0 <u st.ProcSpawnDesc.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                addr @t1, grants_buf
                mem64[t0 + st.ProcSpawnDesc.grants_ptr] = t1
                mem32[t0 + st.ProcSpawnDesc.grants_len] = gcnt:32
                movi @t1, 65536                 // 64 KiB user stack (safe headroom for GVEC + FontService + Kahlua)
                mem64[t0 + st.ProcSpawnDesc.stack_bytes] = t1

                a0 = sc.SYS_PROC_SPAWN
                a1 := jh
                a2 := evmo
                addr @a3, spawn_desc
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                end
            end
            ret
        end

    // record_app_job(job_h, proc_h) — tracks spawned app Job for clean shutdown & reclaims exited slots
    align 4
    record_app_job:
        do
            let jh @ abi.s0, ph @ abi.s1, i @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(frec: u8[64]), align 16
                jh := a0
                ph := a1
                i = 0
                while i <u MAX_APP_JOBS do
                    addr @t0, app_jobs
                    t1 = mem64[t0 + i * 8]
                    if t1 == 0 then
                        mem64[t0 + i * 8] = jh
                        addr @t0, app_procs
                        mem64[t0 + i * 8] = ph
                        goto .done
                    end
                    // Reclaim any already-terminated app slot
                    addr @t0, app_procs
                    a1 = mem64[t0 + i * 8]
                    if a1 ~= 0 then
                        a0 = sc.SYS_PROC_FAULT_INFO
                        addr_stack @a2, frame.frec
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            // Process has exited -> close old handles & reuse slot
                            addr @t0, app_procs
                            a0 = mem64[t0 + i * 8]
                            invoke close_if_nonzero
                            addr @t0, app_jobs
                            a0 = mem64[t0 + i * 8]
                            invoke close_if_nonzero
                            addr @t0, app_jobs
                            mem64[t0 + i * 8] = jh
                            addr @t0, app_procs
                            mem64[t0 + i * 8] = ph
                            goto .done
                        end
                    end
                    i += 1
                end
                // Table full -> close local proc handle, leave running
                a0 := ph
                invoke close_if_nonzero
                a0 := jh
                invoke close_if_nonzero
            .done:
            end
            ret
        end

    // alloc_settings_chan() -> (ret0 = app_end_h, ret1 = slot_idx) or (0, 0)
    align 4
    alloc_settings_chan:
        do
            let i @ abi.s0, ray_end @ abi.s1, app_end @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                i = 0
                while i <u MAX_SETTINGS_CHANS do
                    addr @t0, settings_chans
                    a0 = mem64[t0 + i * 8]
                    if a0 == 0 then
                        a0 = sc.SYS_CHAN_CREATE
                        movi @a1, HANDLE_SELF_JOB
                        a2 = 16
                        a3 = 0
                        addr @a4, chan_ends
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            goto .fail
                        end
                        addr @t0, chan_ends
                        ray_end = mem64[t0 + 0]
                        app_end = mem64[t0 + 8]

                        a0 = sc.SYS_PORT_BIND
                        addr @t0, sst
                        a1 = mem64[t0 + SessionState.port_h]
                        a2 := ray_end
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 := i
                        a4 += KEY_SETTINGS_BASE
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            a0 := ray_end
                            invoke close_if_nonzero
                            a0 := app_end
                            invoke close_if_nonzero
                            goto .fail
                        end
                        addr @t0, settings_chans
                        mem64[t0 + i * 8] = ray_end
                        r0 := app_end
                        r1 := i
                        goto .done
                    end
                    i += 1
                end
            .fail:
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // spawn_panel_service(gex_name_cstr, port_key, out_job_ptr, out_ctl_ptr) -> ret0 = 1 ok, 0 fail
    // Spawns wingull.gex or pelipper.gex in its own isolated child Job with Slots 3..5 + Slot 7.
    align 4
    spawn_panel_service:
        do
            let gname @ abi.s0, pkey @ abi.s1, ojob @ abi.s2, octl @ abi.s3, exec_h @ abi.s4, jh @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pory_w: u64, app_w: u64, ray_c: u64, app_c: u64, gcnt: u64), align 16
                gname := a0
                pkey := a1
                ojob := a2
                octl := a3
                exec_h = 0
                jh = 0
                t0 = 0
                mem64[stack + frame.pory_w] = t0
                mem64[stack + frame.app_w] = t0
                mem64[stack + frame.ray_c] = t0
                mem64[stack + frame.app_c] = t0

                // 1. Carve & seal executable from initrd
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                a2 := gname
                a3 = 1
                invoke load_vmo_from_grd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                // 2. Create bounded child Job (16..64 MiB)
                movi @a0, 16777216
                a1 = 4
                movi @a2, 67108864
                invoke scale_quota
                a0 := r0
                a1 = 64
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                // 3. Create window ChannelEnd pair & register Porygon's end via SHELL_ADD_CLIENT
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                mem64[stack + frame.pory_w] = a0
                a1 = mem64[t0 + 8]
                mem64[stack + frame.app_w] = a1

                invoke register_porygon_client
                if r0 ~= err.OK then
                    goto .fail
                end
                t0 = 0
                mem64[stack + frame.pory_w] = t0        // moved to Porygon!

                // 4. Create shell-control ChannelEnd pair & bind Rayquaza's end to master Port
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a2 = mem64[t0 + 0]
                mem64[stack + frame.ray_c] = a2
                a1 = mem64[t0 + 8]
                mem64[stack + frame.app_c] = a1

                a0 = sc.SYS_PORT_BIND
                addr @t0, sst
                a1 = mem64[t0 + SessionState.port_h]
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 := pkey
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end

                // 5. Build grants: Slot 3 (window), Slot 4 (fonts RO), Slot 5 (icons RO), Slot 7 (shell_ctl)
                a0 = 0
                mem64[stack + frame.gcnt] = a0
                addr @a0, grants_buf
                a1 = mem64[stack + frame.app_w]
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = 1
                mem64[stack + frame.gcnt] = t0

                addr @t0, sst
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 4
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.icons_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 5
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                a0 = mem64[stack + frame.gcnt]
                movi @t0, st.HandleGrant.SIZE
                a0 *= t0
                addr @t0, grants_buf
                a0 += t0
                a1 = mem64[stack + frame.app_c]
                a2 = 7
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = mem64[stack + frame.gcnt]
                t0 += 1
                mem64[stack + frame.gcnt] = t0

                // 6. Spawn process in its isolated Job
                a0 := jh
                a1 := exec_h
                a2 = mem64[stack + frame.gcnt]
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                // Close local proc handle & exec VMO (child now owns its address space)
                a0 := r0
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero

                mem64[ojob] = jh
                t0 = mem64[stack + frame.ray_c]
                mem64[octl] = t0
                r0 = 1
                goto .done

            .fail:
                a0 = mem64[stack + frame.pory_w]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.app_w]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.ray_c]
                invoke close_if_nonzero
                a0 = mem64[stack + frame.app_c]
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // launch_bare_gex_from_initrd(name_cstr, grant_shell_io) -> ret0 = 1 ok, 0 fail
    // Fallback for bare native binaries in initrd (e.g. terminal.gex if Terminal.app not packed yet)
    align 4
    launch_bare_gex_from_initrd:
        do
            let gname @ abi.s0, want_io @ abi.s1, exec_h @ abi.s2, jh @ abi.s3, app_w @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(gcnt: u64), align 16
                gname := a0
                want_io := a1
                exec_h = 0
                jh = 0
                app_w = 0

                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                a2 := gname
                a3 = 1
                invoke load_vmo_from_grd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                movi @a0, 33554432              // 32..128 MiB bounded Job
                a1 = 3
                movi @a2, 134217728
                invoke scale_quota
                a0 := r0
                a1 = 64
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                app_w = mem64[t0 + 8]
                invoke register_porygon_client
                if r0 ~= err.OK then
                    addr @t0, chan_ends
                    a0 = mem64[t0 + 0]
                    invoke close_if_nonzero
                    goto .fail
                end

                // Grants: Slot 3 (window), Slot 4 (fonts), Slot 5 (icons), optional Slot 7 (HANDLE_SHELL_IO)
                addr @a0, grants_buf
                a1 := app_w
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = 1
                mem64[stack + frame.gcnt] = t0

                addr @t0, sst
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 4
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.icons_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 5
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                if want_io ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_shell_io]
                    if t0:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_SHELL_IO
                        a2 = 7
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                end

                a0 := jh
                a1 := exec_h
                a2 = mem64[stack + frame.gcnt]
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                app_w = 0
                a0 := jh
                a1 := r0
                invoke record_app_job
                a0 := exec_h
                invoke close_if_nonzero
                r0 = 1
                goto .done
            .fail:
                a0 := app_w
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // launch_app_bundle(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    // Loads .app GRD1 bundle (GFS /apps/<Name>.app or initrd fallback), parses app.toml via std/toml.asm,
    // spawns either main.gex (runtime="gex") OR a fresh independent Proc+Job from shared RO milotic.gex
    // (runtime="kahlua"), granting ONLY Slots 3..6 + explicit app.toml Slot 7 capability!
    align 4
    launch_app_bundle:
        do
            let bundle_vmo @ abi.s0, bundle_va @ abi.s1, bundle_mlen @ abi.s2, exec_h @ abi.s3, jh @ abi.s4, app_w @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(rel_len: u64, base_len: u64, b_total: u64, own_exec: u64, gcnt: u64, opt_ch: u64, opt_slot: u64), align 16
                bundle_vmo = 0
                bundle_va = 0
                bundle_mlen = 0
                exec_h = 0
                jh = 0
                app_w = 0
                t0 = 0
                mem64[stack + frame.own_exec] = t0
                mem64[stack + frame.opt_ch] = t0

                // 1. Validate & normalize path -> rel_path_buf ("apps/Showcase.app") + base_name_buf ("Showcase.app")
                addr @a2, rel_path_buf
                a3 = 64
                addr @a4, base_name_buf
                a5 = 48
                invoke core.normalize_app_path
                if r0 == 0 then
                    goto .fail
                end
                t0 := r0
                movi @t1, 0xFFFFFFFF
                t0 &= t1
                mem64[stack + frame.rel_len] = t0
                t1 := r0
                t1 >>= 32
                mem64[stack + frame.base_len] = t1

                addr @a0, str_launch_pfx
                invoke log_cstr
                addr @a0, rel_path_buf
                a1 = mem64[stack + frame.rel_len]
                invoke log_bytes
                addr @a0, str_nl
                invoke log_cstr

                // 2. Load .app GRD1 bundle VmObj: GFS first, then initrd fallback by basename
                addr @a0, rel_path_buf
                a1 = mem64[stack + frame.rel_len]
                invoke load_gfs_file_vmo
                if r0 ~= 0 then
                    bundle_vmo := r0
                else
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.initrd_va]
                    a1 = mem64[t0 + SessionState.initrd_bytes]
                    addr @a2, base_name_buf
                    a3 = 0                  // data VMO, not exec!
                    invoke load_vmo_from_grd
                    if r0 == 0 then
                        goto .fail
                    end
                    bundle_vmo := r0
                end

                // 3. Map bundle GRD1 RO & locate app.toml
                a0 := bundle_vmo
                invoke map_grd1_vmo
                if r0 == 0 then
                    goto .fail
                end
                bundle_va := r0
                mem64[stack + frame.b_total] = r1
                bundle_mlen := r1
                bundle_mlen += 4095
                movi @t0, typ.PAGE_MASK
                bundle_mlen &= t0

                a0 := bundle_va
                a1 = mem64[stack + frame.b_total]
                addr @a2, str_app_toml
                a3 = 8
                addr @a4, grd_slice
                invoke core.grd1_find
                if r0 == 0 then
                    goto .fail
                end

                // 4. Parse app.toml via std/toml.asm (session_core.parse_app_manifest)
                addr @t0, grd_slice
                a0 = mem64[t0 + core.GrdSlice.data_off]
                a0 += bundle_va
                a1 = mem64[t0 + core.GrdSlice.data_size]
                addr @a2, manifest_buf
                invoke core.parse_app_manifest
                if r0 == 0 then
                    goto .fail
                end

                // 5. Select executable image VmObj
                addr @t0, manifest_buf
                a0:32 = mem32[t0 + core.AppManifest.runtime]
                if a0:32 == core.RUNTIME_KAHLUA then
                    // Reuse SHARED sealed RO milotic.gex code VmObj — ZERO shared memory/failure domain!
                    addr @t1, sst
                    exec_h = mem64[t1 + SessionState.milotic_vmo]
                    if exec_h == 0 then
                        goto .fail
                    end
                    t1 = 0
                    mem64[stack + frame.own_exec] = t1
                elseif a0:32 == core.RUNTIME_GEX then
                    // Carve & seal native entry (e.g. main.gex) from the .app bundle
                    a0 := bundle_va
                    a1 = mem64[stack + frame.b_total]
                    addr @a2, manifest_buf
                    a2 += core.AppManifest.entry
                    a3 = 1
                    invoke load_vmo_from_grd
                    if r0 == 0 then
                        goto .fail
                    end
                    exec_h := r0
                    t1 = 1
                    mem64[stack + frame.own_exec] = t1
                else
                    goto .fail
                end

                // Unmap bundle from rayquaza's VmSpace before transferring bundle_vmo to child!
                a0 = sc.SYS_VM_UNMAP
                movi @a1, HANDLE_SELF_SPACE
                a2 := bundle_va
                a3 := bundle_mlen
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                bundle_va = 0
                bundle_mlen = 0

                // 6. Create fresh isolated child Job (32..128 MiB quota, 64 max handles)
                movi @a0, 33554432
                a1 = 3
                movi @a2, 134217728
                invoke scale_quota
                a0 := r0
                a1 = 64
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                // 7. Create window ChannelEnd pair & register Porygon's end via SHELL_ADD_CLIENT
                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 32
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                a0 = mem64[t0 + 0]
                app_w = mem64[t0 + 8]
                invoke register_porygon_client
                if r0 ~= err.OK then
                    addr @t0, chan_ends
                    a0 = mem64[t0 + 0]
                    invoke close_if_nonzero
                    goto .fail
                end

                // 8. Build strict least-privilege HandleGrant table (Slots 3..6 + approved Slot 7 ONLY!)
                //    Slot 3 = HANDLE_WINDOW (GRANT_MOVE)
                //    Slot 4 = HANDLE_FONTS  (GRANT_DUP RO)
                //    Slot 5 = HANDLE_ICONS  (GRANT_DUP RO)
                //    Slot 6 = HANDLE_BUNDLE (GRANT_MOVE RO)
                addr @a0, grants_buf
                a1 := app_w
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = 1
                mem64[stack + frame.gcnt] = t0

                addr @t0, sst
                a1 = mem64[t0 + SessionState.fonts_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 4
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                addr @t0, sst
                a1 = mem64[t0 + SessionState.icons_vmo]
                if a1 ~= 0 then
                    a0 = mem64[stack + frame.gcnt]
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 5
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    t0 = mem64[stack + frame.gcnt]
                    t0 += 1
                    mem64[stack + frame.gcnt] = t0
                end

                a0 = mem64[stack + frame.gcnt]
                movi @t0, st.HandleGrant.SIZE
                a0 *= t0
                addr @t0, grants_buf
                a0 += t0
                a1 := bundle_vmo
                a2 = 6
                movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                a4 = st.GRANT_MOVE
                invoke fill_grant
                t0 = mem64[stack + frame.gcnt]
                t0 += 1
                mem64[stack + frame.gcnt] = t0

                // Approved optional Slot 7 capability from app.toml permissions
                addr @t0, manifest_buf
                a5:32 = mem32[t0 + core.AppManifest.permissions]

                t1 := a5
                t1 &= core.PERM_CONSOLE_STREAM
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_shell_io]
                    if t0:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_SHELL_IO
                        a2 = 7
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_WAIT | typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                        goto .grants_ready
                    end
                end

                t1 := a5
                t1 &= core.PERM_SYSTEM_SETTINGS
                if t1 ~= 0 then
                    invoke alloc_settings_chan
                    if r0 ~= 0 then
                        mem64[stack + frame.opt_ch] = r0
                        mem64[stack + frame.opt_slot] = r1
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        a1 := r0
                        a2 = 7
                        movi @a3, typ.RIGHT_ALL
                        a4 = st.GRANT_MOVE
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                        goto .grants_ready
                    end
                end

                t1 := a5
                t1 &= core.PERM_STORAGE_FOLDER
                if t1 ~= 0 then
                    addr @t0, sst
                    t0:32 = mem32[t0 + SessionState.has_gfs]
                    if t0:32 ~= 0 then
                        a0 = mem64[stack + frame.gcnt]
                        movi @t0, st.HandleGrant.SIZE
                        a0 *= t0
                        addr @t0, grants_buf
                        a0 += t0
                        movi @a1, HANDLE_GFS_ROOT
                        a2 = 7
                        movi @a3, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                        a4 = 0
                        invoke fill_grant
                        t0 = mem64[stack + frame.gcnt]
                        t0 += 1
                        mem64[stack + frame.gcnt] = t0
                    end
                end

            .grants_ready:
                // 9. Spawn fresh isolated Proc inside its own Job!
                a0 := jh
                a1 := exec_h
                a2 = mem64[stack + frame.gcnt]
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                // Moved handles are now owned by the child!
                app_w = 0
                bundle_vmo = 0
                t0 = 0
                mem64[stack + frame.opt_ch] = t0

                a0 := jh
                a1 := r0
                invoke record_app_job

                t0 = mem64[stack + frame.own_exec]
                if t0 ~= 0 then
                    a0 := exec_h
                    invoke close_if_nonzero
                end
                r0 = 1
                goto .done

            .fail:
                addr @a0, str_launch_fail
                invoke log_cstr
                a0 = mem64[stack + frame.opt_ch]
                if a0 ~= 0 then
                    invoke close_if_nonzero
                    t0 = mem64[stack + frame.opt_slot]
                    addr @t1, settings_chans
                    a0 = mem64[t1 + t0 * 8]
                    a1 = 0
                    mem64[t1 + t0 * 8] = a1
                    invoke close_if_nonzero
                end
                a0 := app_w
                invoke close_if_nonzero
                a0 := bundle_vmo
                a1 := bundle_va
                a2 := bundle_mlen
                invoke unmap_and_close
                t0 = mem64[stack + frame.own_exec]
                if t0 ~= 0 then
                    a0 := exec_h
                    invoke close_if_nonzero
                end
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // handle_porygon_messages() — forwards SHELL_WINDOW_LIST to Wingull, Pelipper & Settings apps
    align 4
    handle_porygon_messages:
        do
            let blen @ abi.s0, i @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
            .loop:
                addr @t0, sst
                a0 = mem64[t0 + SessionState.porygon_ctl]
                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke recv_chan_msg
                if r1 ~= err.OK then
                    goto .done
                end
                blen := r0

                addr @t0, rx_handle_buf
                a0 = mem64[t0]
                invoke close_if_nonzero

                if blen <u proto.Header.SIZE then
                    goto .loop
                end
                addr @t0, rx_msg_buf
                a0 = mem16[t0 + proto.Header.kind]
                if a0 == proto.SHELL_WINDOW_LIST then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.wingull_ctl]
                    if a0 ~= 0 then
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke send_chan_msg
                    end
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.pelipper_ctl]
                    if a0 ~= 0 then
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke send_chan_msg
                    end
                    i = 0
                    while i <u MAX_SETTINGS_CHANS do
                        addr @t0, settings_chans
                        a0 = mem64[t0 + i * 8]
                        if a0 ~= 0 then
                            addr @a1, rx_msg_buf
                            a2 := blen
                            a3 = 0
                            invoke send_chan_msg
                        end
                        i += 1
                    end
                end
                goto .loop
            .done:
            end
            ret
        end

    // shutdown_session() — kills all session child Jobs cleanly & sends "power off" to overseer.gex!
    align 4
    shutdown_session:
        do
            let i @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @a0, str_poweroff
                invoke log_cstr

                // Kill all launched app Jobs
                i = 0
                while i <u MAX_APP_JOBS do
                    addr @t0, app_jobs
                    a1 = mem64[t0 + i * 8]
                    if a1 ~= 0 then
                        a0 = sc.SYS_JOB_KILL
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        addr @t0, app_jobs
                        a0 = mem64[t0 + i * 8]
                        t1 = 0
                        mem64[t0 + i * 8] = t1
                        invoke close_if_nonzero
                    end
                    addr @t0, app_procs
                    a0 = mem64[t0 + i * 8]
                    t1 = 0
                    mem64[t0 + i * 8] = t1
                    invoke close_if_nonzero
                    i += 1
                end

                // Kill Wingull, Pelipper, and Porygon Jobs
                addr @t0, sst
                a1 = mem64[t0 + SessionState.wingull_job]
                if a1 ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    invoke usys.u_syscall5
                end
                addr @t0, sst
                a1 = mem64[t0 + SessionState.pelipper_job]
                if a1 ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    invoke usys.u_syscall5
                end
                addr @t0, sst
                a1 = mem64[t0 + SessionState.porygon_job]
                if a1 ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    invoke usys.u_syscall5
                end

                // Notify PID 1 overseer.gex with "power off" over HANDLE_OVERSEER_CTL (Slot 8)
                addr @t0, sst
                t1:32 = mem32[t0 + SessionState.has_overseer_ctl]
                if t1:32 ~= 0 then
                    movi @a0, HANDLE_OVERSEER_CTL
                    addr @a1, str_verb_poff
                    a2 = 9
                    a3 = 0
                    invoke send_chan_msg
                end

                addr @t0, sst
                t1 = 1
                mem32[t0 + SessionState.should_exit] = t1:32
            end
            ret
        end

    // handle_shell_client_channel(chan_h, settings_idx_or_neg1)
    // Drains shell commands from Wingull, Pelipper, or a system_settings app (Klink).
    align 4
    handle_shell_client_channel:
        do
            let chan @ abi.s0, sidx @ abi.s1, blen @ abi.s2, kind @ abi.s3, rxh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                chan := a0
                sidx := a1
            .loop:
                a0 := chan
                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke recv_chan_msg
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    // Peer closed: reclaim dynamic settings channel slot if applicable
                    if sidx >=s 0 then
                        if sidx <u MAX_SETTINGS_CHANS then
                            addr @t0, settings_chans
                            a0 = 0
                            mem64[t0 + sidx * 8] = a0
                            a0 := chan
                            invoke close_if_nonzero
                        end
                    end
                    goto .done
                end
                blen := r0
                addr @t0, rx_handle_buf
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    goto .drop_h
                end
                addr @t0, rx_msg_buf
                kind = mem16[t0 + proto.Header.kind]

                if kind == proto.SHELL_LAUNCH_APP then
                    if blen >=u proto.LaunchRequest.SIZE then
                        a0 := t0
                        a0 += proto.LaunchRequest.path
                        a1:32 = mem32[t0 + proto.LaunchRequest.path_len]
                        invoke launch_app_bundle
                    end

                elseif kind == proto.SHELL_POWER_OFF then
                    invoke shutdown_session
                    goto .drop_h

                elseif kind == proto.SHELL_SET_APPEARANCE then
                    if blen >=u proto.AppearanceRequest.SIZE then
                        addr @a0, desktop_cfg
                        addr @a1, rx_msg_buf
                        invoke core.apply_appearance_req
                        // Always forward to Porygon & persist desktop.toml on GFS
                        addr @t0, sst
                        a0 = mem64[t0 + SessionState.porygon_ctl]
                        addr @a1, rx_msg_buf
                        a2 := blen
                        a3 = 0
                        invoke send_chan_msg
                        invoke persist_desktop_toml
                    end

                elseif kind == proto.SHELL_SET_WALLPAPER then
                    // Forward wallpaper update + RO PNG VmObj handle to Porygon
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.porygon_ctl]
                    addr @a1, rx_msg_buf
                    a2 := blen
                    a3 := rxh
                    invoke send_chan_msg
                    if r0 == err.OK then
                        rxh = 0             // handle moved to Porygon!
                    end

                elseif kind == proto.SHELL_ACTIVATE_WINDOW then
                    goto .fwd_porygon
                elseif kind == proto.SHELL_MINIMIZE_WINDOW then
                    goto .fwd_porygon
                elseif kind == proto.SHELL_CLOSE_WINDOW then
                    goto .fwd_porygon
                elseif kind == proto.SHELL_SWITCH_WORKSPACE then
                    goto .fwd_porygon
                elseif kind == proto.SHELL_TOGGLE_OVERVIEW then
                .fwd_porygon:
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.porygon_ctl]
                    addr @a1, rx_msg_buf
                    a2 := blen
                    a3 = 0
                    invoke send_chan_msg
                end

            .drop_h:
                a0 := rxh
                invoke close_if_nonzero
                goto .loop
            .done:
            end
            ret
        end

    // probe_optional_handles()
    align 4
    probe_optional_handles:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                // Slot 4: HANDLE_INPUT (OBJ_DEVICE)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_INPUT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_DEVICE then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_input] = t1:32
                    end
                end

                // Slot 6: HANDLE_GFS_ROOT (OBJ_DIR)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_GFS_ROOT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_DIR then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_gfs] = t1:32
                    end
                end

                // Slot 7: HANDLE_SHELL_IO (OBJ_BYTE_STREAM)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_SHELL_IO
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_shell_io] = t1:32
                    end
                end

                // Slot 8: HANDLE_OVERSEER_CTL (OBJ_CHANNEL_END)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_OVERSEER_CTL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_CHANNEL_END then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_overseer_ctl] = t1:32
                    end
                end

                // Slot 9: HANDLE_SERIAL (OBJ_BYTE_STREAM)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, HANDLE_SERIAL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    t0 := r0
                    t0 &= 0xFFFF
                    if t0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, sst
                        t1 = 1
                        mem32[t0 + SessionState.has_serial] = t1:32
                        r0 >>= 16
                        movi @t1, typ.RIGHT_DUP | typ.RIGHT_TRANSFER
                        r0 &= t1
                        if r0 == t1 then
                            t1 = 1
                            mem32[t0 + SessionState.serial_can_dup] = t1:32
                        end
                    end
                end
            end
            ret
        end

    // spawn_porygon() -> ret0 = 1 ok, 0 fail
    align 4
    spawn_porygon:
        do
            let exec_h @ abi.s0, jh @ abi.s1, ray_ctl @ abi.s2, pory_ctl @ abi.s3, gcnt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                exec_h = 0
                jh = 0
                ray_ctl = 0
                pory_ctl = 0

                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, str_porygon_gex
                a3 = 1
                invoke load_vmo_from_grd
                if r0 == 0 then
                    goto .fail
                end
                exec_h := r0

                movi @a0, 33554432              // 32..256 MiB bounded Job for Porygon
                a1 = 2
                movi @a2, 268435456
                invoke scale_quota
                a0 := r0
                a1 = 128
                invoke create_bounded_job
                if r0 == 0 then
                    goto .fail
                end
                jh := r0

                a0 = sc.SYS_CHAN_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 64
                a3 = 0
                addr @a4, chan_ends
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                addr @t0, chan_ends
                ray_ctl = mem64[t0 + 0]
                pory_ctl = mem64[t0 + 8]

                // Grants for Porygon:
                //   Slot 3 = HANDLE_DISPLAY (DUP)
                //   Slot 4 = HANDLE_INPUT   (DUP, optional)
                //   Slot 5 = pory_ctl       (MOVE)
                //   Slot 6 = assets_vmo     (DUP RO)
                //   Slot 7 = HANDLE_SERIAL  (DUP WRITE|INSPECT, optional)
                addr @a0, grants_buf
                movi @a1, HANDLE_DISPLAY
                a2 = 3
                movi @a3, typ.RIGHT_ALL
                a4 = 0
                invoke fill_grant
                gcnt = 1

                addr @t0, sst
                t0:32 = mem32[t0 + SessionState.has_input]
                if t0:32 ~= 0 then
                    a0 := gcnt
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    movi @a1, HANDLE_INPUT
                    a2 = 4
                    movi @a3, typ.RIGHT_ALL
                    a4 = 0
                    invoke fill_grant
                    gcnt += 1
                end

                a0 := gcnt
                movi @t0, st.HandleGrant.SIZE
                a0 *= t0
                addr @t0, grants_buf
                a0 += t0
                a1 := pory_ctl
                a2 = 5
                movi @a3, typ.RIGHT_ALL
                a4 = st.GRANT_MOVE
                invoke fill_grant
                gcnt += 1

                addr @t0, sst
                a1 = mem64[t0 + SessionState.assets_vmo]
                if a1 ~= 0 then
                    a0 := gcnt
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    a2 = 6
                    movi @a3, typ.RIGHT_READ | typ.RIGHT_MAP | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    gcnt += 1
                end

                addr @t0, sst
                t0:32 = mem32[t0 + SessionState.serial_can_dup]
                if t0:32 ~= 0 then
                    a0 := gcnt
                    movi @t0, st.HandleGrant.SIZE
                    a0 *= t0
                    addr @t0, grants_buf
                    a0 += t0
                    movi @a1, HANDLE_SERIAL
                    a2 = 7
                    movi @a3, typ.RIGHT_WRITE | typ.RIGHT_INSPECT
                    a4 = 0
                    invoke fill_grant
                    gcnt += 1
                end

                a0 := jh
                a1 := exec_h
                a2 := gcnt
                invoke spawn_in_job
                if r0 == 0 then
                    goto .fail
                end
                pory_ctl = 0
                a0 := r0
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero

                addr @t0, sst
                mem64[t0 + SessionState.porygon_job] = jh
                mem64[t0 + SessionState.porygon_ctl] = ray_ctl

                // Bind Porygon's ShellControl channel to master Port
                a0 = sc.SYS_PORT_BIND
                a1 = mem64[t0 + SessionState.port_h]
                a2 := ray_ctl
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_PORYGON_CTL
                a5 = 0
                invoke usys.u_syscall5
                r0 = 1
                goto .done

            .fail:
                a0 := pory_ctl
                invoke close_if_nonzero
                a0 := ray_ctl
                invoke close_if_nonzero
                a0 := exec_h
                invoke close_if_nonzero
                if jh ~= 0 then
                    a0 = sc.SYS_JOB_KILL
                    a1 := jh
                    invoke usys.u_syscall5
                    a0 := jh
                    invoke close_if_nonzero
                end
                r0 = 0
            .done:
            end
            ret
        end

    // ========================================================================
    // Entry Point
    // ========================================================================
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_i @ abi.s1, ev_p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize default appearance config & probe optional pre-wired handles
            addr @a0, desktop_cfg
            invoke core.init_desktop_config
            invoke probe_optional_handles
            addr @a0, str_boot
            invoke log_cstr

            // 2. Create master session Port + private GFS transaction Port
            a0 = sc.SYS_PORT_CREATE
            movi @a1, HANDLE_SELF_JOB
            a2 = 64
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end
            addr @t0, sst
            mem64[t0 + SessionState.port_h] = r0

            a0 = sc.SYS_PORT_CREATE
            movi @a1, HANDLE_SELF_JOB
            a2 = 8
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                addr @t0, sst
                mem64[t0 + SessionState.fs_port_h] = r0
            end

            // 3. Map RO initrd GRD1 (Slot 5)
            movi @a0, HANDLE_INITRD
            invoke map_grd1_vmo
            if r0 == 0 then
                addr @a0, str_err_initrd
                invoke log_cstr
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end
            addr @t0, sst
            mem64[t0 + SessionState.initrd_va] = r0
            mem64[t0 + SessionState.initrd_bytes] = r1

            // 4. Carve rayquaza.grd (or fall back to HANDLE_INITRD for Porygon's HANDLE_ASSETS)
            a0 := r0
            a1 := r1
            addr @a2, str_rayquaza_grd
            a3 = 0
            invoke load_vmo_from_grd
            if r0 ~= 0 then
                addr @t0, sst
                mem64[t0 + SessionState.assets_vmo] = r0
                t1 = 1
                mem32[t0 + SessionState.assets_owned] = t1:32
                a0 := r0
                invoke map_grd1_vmo
                addr @t0, sst
                mem64[t0 + SessionState.assets_va] = r0
                mem64[t0 + SessionState.assets_bytes] = r1
            else
                addr @t0, sst
                movi @t1, HANDLE_INITRD
                mem64[t0 + SessionState.assets_vmo] = t1
            end

            // 5. Prepare shared immutable RO VmObj for fonts.gfnt (rayquaza.grd -> initrd -> GFS)
            addr @t0, sst
            a0 = mem64[t0 + SessionState.assets_va]
            a1 = mem64[t0 + SessionState.assets_bytes]
            addr @a2, str_fonts_gfnt
            a3 = 0
            invoke load_vmo_from_grd
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, str_fonts_gfnt
                a3 = 0
                invoke load_vmo_from_grd
            end
            if r0 == 0 then
                addr @a0, str_fonts_gfnt
                a1 = 10
                invoke load_gfs_file_vmo
            end
            addr @t0, sst
            mem64[t0 + SessionState.fonts_vmo] = r0

            // 6. Prepare shared immutable RO VmObj for icons.gvp (GFS /icons.gvp -> rayquaza.grd core_icons.gvp -> initrd)
            addr @a0, str_icons_gvp
            a1 = 9
            invoke load_gfs_file_vmo
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.assets_va]
                a1 = mem64[t0 + SessionState.assets_bytes]
                addr @a2, str_core_icons
                a3 = 0
                invoke load_vmo_from_grd
            end
            if r0 == 0 then
                addr @t0, sst
                a0 = mem64[t0 + SessionState.initrd_va]
                a1 = mem64[t0 + SessionState.initrd_bytes]
                addr @a2, str_core_icons
                a3 = 0
                invoke load_vmo_from_grd
            end
            addr @t0, sst
            mem64[t0 + SessionState.icons_vmo] = r0

            // 7. Prepare shared SEALED executable VmObj for milotic.gex (shared code pages, isolated Jobs per Kahlua .app!)
            addr @t0, sst
            a0 = mem64[t0 + SessionState.initrd_va]
            a1 = mem64[t0 + SessionState.initrd_bytes]
            addr @a2, str_milotic_gex
            a3 = 1
            invoke load_vmo_from_grd
            addr @t0, sst
            mem64[t0 + SessionState.milotic_vmo] = r0

            // 8. Spawn Porygon compositor in its own isolated Job
            invoke spawn_porygon
            if r0 == 0 then
                addr @a0, str_err_porygon
                invoke log_cstr
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end

            // 9. Spawn standalone Pantheon shell services (Wingull Top Bar + Pelipper Floating Dock)
            addr @a0, str_wingull_gex
            a1 = KEY_WINGULL_CTL
            addr @a2, sst
            a2 += SessionState.wingull_job
            addr @a3, sst
            a3 += SessionState.wingull_ctl
            invoke spawn_panel_service

            addr @a0, str_pelipper_gex
            a1 = KEY_PELIPPER_CTL
            addr @a2, sst
            a2 += SessionState.pelipper_job
            addr @a3, sst
            a3 += SessionState.pelipper_ctl
            invoke spawn_panel_service

            // 10. Load /settings/desktop.toml (if GFS mounted) & push initial SHELL_SET_APPEARANCE to Porygon
            invoke load_desktop_toml
            invoke send_appearance_to_porygon

            // 11. Launch Terminal.app (from /apps/Terminal.app bundle or initrd terminal.gex fallback)
            addr @a0, str_terminal_app
            a1 = 18
            invoke launch_app_bundle
            if r0 == 0 then
                addr @a0, str_terminal_gex
                a1 = 1
                invoke launch_bare_gex_from_initrd
            end

            addr @a0, str_ready
            invoke log_cstr

            // 12. 0%-Idle-CPU Single-Port Session Event Loop
        .event_loop:
            addr @t0, sst
            t1:32 = mem32[t0 + SessionState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_clean
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + SessionState.port_h]
            addr @a2, port_evs
            a3 = 16
            a4 = 0                      // infinite timeout: 0% idle CPU!
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .event_loop
            end

            ev_cnt := r0
            ev_i = 0
            while ev_i <u ev_cnt do
                ev_p := ev_i
                ev_p <<= 6              // PortEvent.SIZE == 64
                addr @t0, port_evs
                ev_p += t0
                a0 = mem64[ev_p + ipc.PortEvent.user_key]

                if a0 == KEY_PORYGON_CTL then
                    invoke handle_porygon_messages
                elseif a0 == KEY_WINGULL_CTL then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.wingull_ctl]
                    a1 = -1
                    invoke handle_shell_client_channel
                elseif a0 == KEY_PELIPPER_CTL then
                    addr @t0, sst
                    a0 = mem64[t0 + SessionState.pelipper_ctl]
                    a1 = -1
                    invoke handle_shell_client_channel
                elseif a0 >=u KEY_SETTINGS_BASE then
                    a1 := a0
                    a1 -= KEY_SETTINGS_BASE
                    if a1 <u MAX_SETTINGS_CHANS then
                        addr @t0, settings_chans
                        a0 = mem64[t0 + a1 * 8]
                        invoke handle_shell_client_channel
                    end
                end
                ev_i += 1
            end
            goto .event_loop

        .exit_clean:
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

    emit usys.text
    emit toml.text
    emit math.text
    emit color.text
    emit core.text
end
