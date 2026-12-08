// user/rayquaza/porygon/porygon.asm — Groudon Pure-CSD Bare-Metal Compositor & Window Manager
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X GEX_KIND_USER, `--no-simd`.
// Spec: docs/spec/14-rayquaza-architecture.md
//
// Pre-Wired Handle Slots:
//   Slot 0..2: Self Proc / Self VmSpace / Self Job
//   Slot 3:    HANDLE_DISPLAY  (DEV_KIND_DISPLAY)
//   Slot 4:    HANDLE_INPUT    (optional DEV_KIND_INPUT)
//   Slot 5:    HANDLE_SHELL    (optional ChannelEnd for privileged ShellControl)
//   Slot 6:    HANDLE_ASSETS   (optional RO GRD1 pack with wallpapers + core_icons.gvp)
//   Slot 7:    HANDLE_SERIAL   (optional serial log ByteStream)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surface
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/vector.asm" as vector
import "user/lib/rayquaza/protocol.asm" as proto
import "user/rayquaza/porygon/state.asm" as pstate
import "user/rayquaza/porygon/compose.asm" as comp
import "user/rayquaza/porygon/input.asm" as inp

if_arch x86
    bits 64
end

export _start

// ============================================================================
// Machine-Checked Contracts
// ============================================================================

contract try_modeset
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract init_display
    inputs    none
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract init_optional_handles
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract recv_channel_msg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

contract handle_shell_messages
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 6656
    stack_net 0
end

contract handle_client_messages
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1024
    stack_net 0
end

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    str_ready_pfx:      byte "[porygon] ready ", 0
    str_x:              byte "x", 0
    str_scale_eq:       byte " scale=", 0
    str_opened_pfx:     byte "[porygon] opened ", 0
    str_closed_pfx:     byte "[porygon] closed ", 0
    str_rej_move:       byte "[porygon] rejected begin_move bad_serial\n", 0
    str_rej_resize:     byte "[porygon] rejected begin_resize bad_serial\n", 0
    str_appearance_pfx: byte "[porygon] appearance theme=", 0
    str_accent_eq:      byte " accent=", 0
    str_overview_pfx:   byte "[porygon] overview=", 0
    str_nl:             byte "\n", 0

    emit codec.rodata
    emit deflate.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vector.rodata
    emit pstate.rodata
    emit comp.rodata
    emit inp.rodata
end

// ============================================================================
// Zero-Initialized BSS State
// ============================================================================

region bss, write, nobits, align=16
    dev_info_buf:   reserve u8[devt.DevInfo.SIZE]
    port_ev_buf:    reserve u8[16 * ipc.PortEvent.SIZE]
    rx_msg_buf:     reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle_buf:  reserve u64

    emit pstate.bss
    emit comp.bss
    emit inp.bss
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // try_modeset(w, h) -> ret0 = 1 ok, 0 failed
    align 4
    try_modeset:
        do
            let w @ abi.s0, h @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            if a0 == 0 then
                r0 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                w := a0
                h := a1
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_MODESET_COMMIT
                a3 := w
                a3 <<= 32
                a3 |= h
                a4 = devt.FMT_XRGB8888
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 = 1
                else
                    r0 = 0
                end
            end
            ret
        end

    // init_display() -> ret0 = 1 ok, 0 failed
    align 4
    init_display:
        do
            let w @ abi.s0, h @ abi.s1, fb_bytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                // 1. Query native display info
                a0 = sc.SYS_DEV_QUERY
                movi @a1, pstate.HANDLE_DISPLAY
                addr @a2, dev_info_buf
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 2. Acquire exclusive display lease
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end

                // 3. Commit native DevInfo mode, fallback 1024x768 -> 800x600 -> 640x480
                addr @t0, dev_info_buf
                w:32 = mem32[t0 + devt.DevInfo.block_bytes]
                h:32 = mem32[t0 + devt.DevInfo.aux0]
                if w ~= 0 then
                    if h ~= 0 then
                        a0 := w
                        a1 := h
                        invoke try_modeset
                        if r0 ~= 0 then
                            goto .mode_ok
                        end
                    end
                end
                w = 1024
                h = 768
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 ~= 0 then
                    goto .mode_ok
                end
                w = 800
                h = 600
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 ~= 0 then
                    goto .mode_ok
                end
                w = 640
                h = 480
                a0 := w
                a1 := h
                invoke try_modeset
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end

            .mode_ok:
                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.screen_w] = w:32
                mem32[t0 + pstate.CompositorState.screen_h] = h:32
                t1 := w
                t1 <<= 2
                mem32[t0 + pstate.CompositorState.screen_stride_bytes] = t1:32

                fb_bytes := t1
                fb_bytes *= h
                fb_bytes += 4095
                movi @t1, typ.PAGE_MASK
                fb_bytes &= t1
                mem64[t0 + pstate.CompositorState.scanout_bytes] = fb_bytes
                mem64[t0 + pstate.CompositorState.wallpaper_bytes] = fb_bytes

                // 4. Allocate & map scanout backing VmObj
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, pstate.HANDLE_SELF_JOB
                a2 := fb_bytes
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.scanout_vmo] = r0

                a2 := r0
                movi @a0, pstate.HANDLE_SELF_SPACE
                a1 = 0
                a3 = 0
                a4 := fb_bytes
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.scanout_va] = r0

                // 5. Import scanout backing into Display endpoint
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_DISPLAY
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                a3 = mem64[t0 + pstate.CompositorState.scanout_vmo]
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.scanout_backing_id] = r0

                // 6. Allocate & map wallpaper cache VmObj
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, pstate.HANDLE_SELF_JOB
                a2 := fb_bytes
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.wallpaper_vmo] = r0

                a2 := r0
                movi @a0, pstate.HANDLE_SELF_SPACE
                a1 = 0
                a3 = 0
                a4 := fb_bytes
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, pstate.comp
                mem64[t0 + pstate.CompositorState.wallpaper_va] = r0

                r0 = 1
            .done:
            end
            ret
        end

    // init_optional_handles() — probes Serial, Input, Shell, Assets handles & binds to Port
    align 4
    init_optional_handles:
        do
            let ava @ abi.s0, asz @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                // 1. Optional serial ByteStream (Slot 7)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_SERIAL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_BYTE_STREAM then
                        addr @t0, pstate.comp
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.has_serial] = t1:32
                    end
                end

                // 2. Create single master Port (cap = 64)
                a0 = sc.SYS_PORT_CREATE
                movi @a1, pstate.HANDLE_SELF_JOB
                a2 = ipc.PORT_MAX_CQ
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, pstate.comp
                    mem64[t0 + pstate.CompositorState.port_h] = r0
                end

                // 3. Optional DEV_KIND_INPUT (Slot 4)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_INPUT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_DEVICE then
                        a0 = sc.SYS_DEV_LEASE_ACQUIRE
                        movi @a1, pstate.HANDLE_INPUT
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            a0 = sc.SYS_PORT_BIND
                            addr @t0, pstate.comp
                            a1 = mem64[t0 + pstate.CompositorState.port_h]
                            movi @a2, pstate.HANDLE_INPUT
                            a3 = ipc.SIG_READABLE
                            a4 = pstate.KEY_INPUT
                            a5 = 0
                            invoke usys.u_syscall5
                            addr @t0, pstate.comp
                            t1 = 1
                            mem32[t0 + pstate.CompositorState.has_input] = t1:32
                        end
                    end
                end

                // 4. Optional ShellControl ChannelEnd (Slot 5)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_SHELL
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_CHANNEL_END then
                        a0 = sc.SYS_PORT_BIND
                        addr @t0, pstate.comp
                        a1 = mem64[t0 + pstate.CompositorState.port_h]
                        movi @a2, pstate.HANDLE_SHELL
                        a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                        a4 = pstate.KEY_SHELL
                        a5 = 0
                        invoke usys.u_syscall5
                        addr @t0, pstate.comp
                        t1 = 1
                        mem32[t0 + pstate.CompositorState.has_shell] = t1:32
                    end
                end

                // 5. Optional Assets GRD1 VmObj (Slot 6)
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, pstate.HANDLE_ASSETS
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    r0 &= 0xFFFF
                    if r0 == typ.OBJ_VMOBJ then
                        movi @a0, pstate.HANDLE_SELF_SPACE
                        a1 = 0
                        movi @a2, pstate.HANDLE_ASSETS
                        a3 = 0
                        movi @a4, typ.PAGE_SIZE
                        a5 = mm.VM_PROT_READ
                        invoke usys.u_sys_vm_map
                        if r1 == err.OK then
                            ava := r0
                            t0:32 = mem32[ava + st.Grd1Header.magic]
                            movi @t1, st.GRD1_MAGIC
                            if t0:32 == t1:32 then
                                asz = mem64[ava + st.Grd1Header.total_bytes]
                                a0 = sc.SYS_VM_UNMAP
                                movi @a1, pstate.HANDLE_SELF_SPACE
                                a2 := ava
                                movi @a3, typ.PAGE_SIZE
                                a4 = 0
                                a5 = 0
                                invoke usys.u_syscall5

                                movi @a0, pstate.HANDLE_SELF_SPACE
                                a1 = 0
                                movi @a2, pstate.HANDLE_ASSETS
                                a3 = 0
                                a4 := asz
                                a5 = mm.VM_PROT_READ
                                invoke usys.u_sys_vm_map
                                if r1 == err.OK then
                                    addr @t0, pstate.comp
                                    mem64[t0 + pstate.CompositorState.assets_va] = r0
                                    mem64[t0 + pstate.CompositorState.assets_bytes] = asz
                                    t1 = 1
                                    mem32[t0 + pstate.CompositorState.has_assets] = t1:32
                                end
                            else
                                a0 = sc.SYS_VM_UNMAP
                                movi @a1, pstate.HANDLE_SELF_SPACE
                                a2 := ava
                                movi @a3, typ.PAGE_SIZE
                                a4 = 0
                                a5 = 0
                                invoke usys.u_syscall5
                            end
                        end
                    end
                end
            end
            ret
        end

    // recv_channel_msg(chan_h, out_bytes_ptr, out_cap, out_handle_ptr) -> (ret0=bytes_read, ret1=err)
    align 4
    recv_channel_msg:
        do
            let chan @ abi.s0, bptr @ abi.s1, bcap @ abi.s2, hptr @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(desc: u8[ipc.ChanMsgDesc.SIZE]), align 16
                chan := a0
                bptr := a1
                bcap := a2
                hptr := a3

                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = bptr
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = bcap:32
                if hptr ~= 0 then
                    a0 = 0
                    mem64[hptr] = a0
                    mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = hptr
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
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                movi @t0, 0xFFFFFFFF
                r0 &= t0
            end
            ret
        end

    // handle_shell_messages() — drains privileged ShellControl messages from HANDLE_SHELL
    align 4
    handle_shell_messages:
        do
            let blen @ abi.s0, kind @ abi.s1, rxh @ abi.s2, i @ abi.s3, slotp @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            .loop:
                movi @a0, pstate.HANDLE_SHELL
                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke recv_channel_msg
                if r1 ~= err.OK then
                    goto .done
                end
                blen := r0
                addr @t0, rx_handle_buf
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    goto .loop
                end

                addr @t0, rx_msg_buf
                kind = mem16[t0 + proto.Header.kind]

                if kind == proto.SHELL_ADD_CLIENT then
                    if rxh == 0 then
                        goto .loop
                    end
                    // Allocate free SurfaceSlot
                    i = 0
                    while i <u pstate.MAX_SURFACES do
                        a0 := i
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 == 0 then
                            t1 = 1
                            mem32[slotp + pstate.SurfaceSlot.in_use] = t1:32
                            mem64[slotp + pstate.SurfaceSlot.channel] = rxh
                            // Bind new client ChannelEnd to Porygon's single Port
                            a0 = sc.SYS_PORT_BIND
                            addr @t0, pstate.comp
                            a1 = mem64[t0 + pstate.CompositorState.port_h]
                            a2 := rxh
                            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                            a4 := i
                            a4 += pstate.KEY_CLIENT_BASE
                            a5 = 0
                            invoke usys.u_syscall5
                            rxh = 0
                            break
                        end
                        i += 1
                    end
                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end

                elseif kind == proto.SHELL_ACTIVATE_WINDOW then
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke pstate.find_slot_by_id
                    if r0 >=s 0 then
                        i := r0
                        a0 := i
                        invoke pstate.slot_ptr
                        slotp := r0
                        addr @t0, pstate.comp
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.workspace]
                        t1:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                        if a0:32 ~= t1:32 then
                            invoke inp.switch_workspace
                        end
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        t0 &= proto.STATE_MINIMIZED
                        if t0 ~= 0 then
                            a0 := i
                            a1 = proto.REQUEST_RESTORE
                            invoke inp.apply_window_state
                        end
                        a0 := i
                        invoke inp.set_focus
                        invoke pstate.mark_full_repaint
                    end

                elseif kind == proto.SHELL_MINIMIZE_WINDOW then
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke pstate.find_slot_by_id
                    if r0 >=s 0 then
                        a0 := r0
                        a1 = proto.REQUEST_MINIMIZE
                        invoke inp.apply_window_state
                    end

                elseif kind == proto.SHELL_CLOSE_WINDOW then
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke pstate.find_slot_by_id
                    if r0 >=s 0 then
                        a0 := r0
                        invoke pstate.slot_ptr
                        a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                        a1 = proto.EVENT_CLOSE_REQUESTED
                        a2 = 0
                        a3 = 0
                        invoke pstate.send_header
                    end

                elseif kind == proto.SHELL_SWITCH_WORKSPACE then
                    addr @t0, rx_msg_buf
                    a0:32 = mem32[t0 + proto.Header.aux]
                    invoke inp.switch_workspace

                elseif kind == proto.SHELL_TOGGLE_OVERVIEW then
                    invoke inp.toggle_overview
                    addr @a0, str_overview_pfx
                    invoke pstate.log_cstr
                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.overview_active]
                    invoke pstate.log_u64_dec
                    addr @a0, str_nl
                    invoke pstate.log_cstr

                elseif kind == proto.SHELL_SET_APPEARANCE then
                    if blen >=u proto.AppearanceRequest.SIZE then
                        // Track whether theme or scale changed
                        i = 0               // bit0 = theme changed, bit1 = scale changed
                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.AppearanceRequest.theme]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1 <=u color.THEME_DARK then
                                addr @t1, pstate.comp
                                a2:32 = mem32[t1 + pstate.CompositorState.theme]
                                if a2:32 ~= a1:32 then
                                    mem32[t1 + pstate.CompositorState.theme] = a1:32
                                    i |= 1
                                end
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.AppearanceRequest.accent]
                        movi @t0, 0xFFFFFFFF
                        if a1:32 ~= t0:32 then
                            if a1 <u color.ACCENT_COUNT then
                                addr @t1, pstate.comp
                                mem32[t1 + pstate.CompositorState.accent] = a1:32
                            end
                        end

                        addr @a0, rx_msg_buf
                        a1:32 = mem32[a0 + proto.AppearanceRequest.scale_q16]
                        if a1 ~= 0 then
                            movi @t0, 32768
                            if a1 <u t0 then
                                a1 := t0
                            end
                            movi @t0, 262144
                            if a1 >u t0 then
                                a1 := t0
                            end
                            addr @t1, pstate.comp
                            a2:32 = mem32[t1 + pstate.CompositorState.scale_q16]
                            if a2:32 ~= a1:32 then
                                mem32[t1 + pstate.CompositorState.scale_q16] = a1:32
                                i |= 2
                            end
                        end

                        t0 := i
                        t0 &= 1
                        if t0 ~= 0 then
                            invoke comp.load_wallpaper_for_theme
                        end
                        t0 := i
                        t0 &= 2
                        if t0 ~= 0 then
                            invoke pstate.recompute_work_area
                            invoke comp.render_cursor_bitmap
                        end

                        // Broadcast EVENT_CONFIGURED to EVERY open surface
                        i = 0
                        while i <u pstate.MAX_SURFACES do
                            a0 := i
                            invoke pstate.slot_ptr
                            slotp := r0
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                            if t0:32 >=u 2 then
                                // Keep maximized windows fitted to updated work area
                                t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                t0 &= proto.STATE_MAXIMIZED
                                if t0 ~= 0 then
                                    addr @t1, pstate.comp
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_x]
                                    mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_y]
                                    mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_w]
                                    mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                                    a0:32 = mem32[t1 + pstate.CompositorState.work_h]
                                    mem32[slotp + pstate.SurfaceSlot.height] = a0:32
                                end
                                a0 := slotp
                                invoke pstate.send_configure
                            end
                            i += 1
                        end

                        // Log appearance change beacon
                        addr @a0, str_appearance_pfx
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.theme]
                        invoke pstate.log_u64_dec
                        addr @a0, str_accent_eq
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.accent]
                        invoke pstate.log_u64_dec
                        addr @a0, str_scale_eq
                        invoke pstate.log_cstr
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke pstate.log_u64_dec
                        addr @a0, str_nl
                        invoke pstate.log_cstr

                        invoke pstate.mark_full_repaint
                        invoke pstate.broadcast_window_list
                    end

                elseif kind == proto.SHELL_SET_WALLPAPER then
                    if rxh ~= 0 then
                        addr @t0, rx_msg_buf
                        a1:32 = mem32[t0 + proto.Header.aux]
                        a0 := rxh
                        invoke comp.load_custom_wallpaper
                        rxh = 0
                    end
                end

                // Close any unconsumed handle
                if rxh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := rxh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                goto .loop
            .done:
            end
            ret
        end

    // handle_client_messages(slot_idx) — drains Rayquaza Protocol v1 messages from client channel
    align 4
    handle_client_messages:
        do
            let sidx @ abi.s0, slotp @ abi.s1, blen @ abi.s2, kind @ abi.s3, rxh @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u pstate.MAX_SURFACES then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(old_vmo: u64, old_va: u64, old_mb: u64, map_b: u64, pool_chg: u64, dmg_i: u64, dmg_cnt: u64, surf_px_x: u64, surf_px_y: u64), align 16
                sidx := a0
                invoke pstate.slot_ptr
                slotp := r0

            .loop:
                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                if t0:32 == 0 then
                    goto .done
                end
                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                if a0 == 0 then
                    goto .done
                end

                addr @a1, rx_msg_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle_buf
                invoke recv_channel_msg
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    // Peer closed or channel error -> clean up surface & VMOs with zero leaks!
                    a0 := sidx
                    invoke pstate.cleanup_surface
                    goto .done
                end

                blen := r0
                addr @t0, rx_handle_buf
                rxh = mem64[t0]

                if blen <u proto.Header.SIZE then
                    goto .drop_rx_h
                end

                addr @a5, rx_msg_buf
                kind = mem16[a5 + proto.Header.kind]

                // ---- MSG_OPEN ----
                if kind == proto.MSG_OPEN then
                    if blen <u proto.OpenRequest.SIZE then
                        goto .drop_rx_h
                    end
                    addr @t0, pstate.comp
                    a0:32 = mem32[t0 + pstate.CompositorState.next_surface_id]
                    a1 := a0
                    a1 += 1
                    mem32[t0 + pstate.CompositorState.next_surface_id] = a1:32
                    mem32[slotp + pstate.SurfaceSlot.surface_id] = a0:32

                    a1:32 = mem32[a5 + proto.OpenRequest.role]
                    if a1 == 0 then
                        a1 = proto.ROLE_WINDOW
                    end
                    mem32[slotp + pstate.SurfaceSlot.role] = a1:32
                    a2:32 = mem32[a5 + proto.OpenRequest.anchor]
                    mem32[slotp + pstate.SurfaceSlot.anchor] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.exclusive_zone]
                    mem32[slotp + pstate.SurfaceSlot.exclusive_zone] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.corner_radius]
                    if a2 == 0 then
                        if a1 == proto.ROLE_WINDOW then
                            a2 = 6
                        end
                    end
                    mem32[slotp + pstate.SurfaceSlot.corner_radius] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.surface_flags]
                    mem32[slotp + pstate.SurfaceSlot.surface_flags] = a2:32
                    a2:32 = mem32[a5 + proto.OpenRequest.parent_id]
                    mem32[slotp + pstate.SurfaceSlot.parent_id] = a2:32

                    a2:32 = mem32[a5 + proto.OpenRequest.min_width]
                    if a2 <u 64 then
                        a2 = 120
                    end
                    mem32[slotp + pstate.SurfaceSlot.min_width] = a2:32
                    a3:32 = mem32[a5 + proto.OpenRequest.min_height]
                    if a3 <u 48 then
                        a3 = 80
                    end
                    mem32[slotp + pstate.SurfaceSlot.min_height] = a3:32

                    a2:32 = mem32[a5 + proto.OpenRequest.width]
                    if a2 <u 64 then
                        a2 = 400
                    end
                    a3:32 = mem32[a5 + proto.OpenRequest.height]
                    if a3 <u 24 then
                        a3 = 300
                    end
                    mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.height] = a3:32
                    mem32[slotp + pstate.SurfaceSlot.saved_width] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.saved_height] = a3:32

                    // Copy bounded title & app_id
                    a2:32 = mem32[a5 + proto.OpenRequest.title_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem32[slotp + pstate.SurfaceSlot.title_len] = a2:32
                    a0 := a5
                    a0 += proto.OpenRequest.title
                    a1 := slotp
                    a1 += pstate.SurfaceSlot.title
                    a3 = 0
                    while a3 <u a2 do
                        t1 = mem8[a0 + a3]
                        mem8[a1 + a3] = t1
                        a3 += 1
                    end
                    t1 = 0
                    mem8[a1 + a3] = t1

                    a2:32 = mem32[a5 + proto.OpenRequest.app_id_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem32[slotp + pstate.SurfaceSlot.app_id_len] = a2:32
                    a0 := a5
                    a0 += proto.OpenRequest.app_id
                    a1 := slotp
                    a1 += pstate.SurfaceSlot.app_id
                    a3 = 0
                    while a3 <u a2 do
                        t1 = mem8[a0 + a3]
                        mem8[a1 + a3] = t1
                        a3 += 1
                    end
                    t1 = 0
                    mem8[a1 + a3] = t1

                    // Assign workspace, Z order, panel visibility & mark open (in_use = 2)
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                    mem32[slotp + pstate.SurfaceSlot.workspace] = a2:32
                    a2:32 = mem32[t0 + pstate.CompositorState.next_z_order]
                    a2 += 1
                    mem32[t0 + pstate.CompositorState.next_z_order] = a2:32
                    mem32[slotp + pstate.SurfaceSlot.z_order] = a2:32
                    a2 = 1
                    mem32[slotp + pstate.SurfaceSlot.panel_visible] = a2:32
                    a2 = 2
                    mem32[slotp + pstate.SurfaceSlot.in_use] = a2:32

                    // Initial placement by role
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                    if a1:32 == proto.ROLE_PANEL then
                        invoke pstate.recompute_work_area
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        mem64[stack + frame.old_vmo] = r0       // screen_log_w
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                        a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                        invoke math.px_to_pt
                        a3 := r0                                // screen_log_h
                        a2 = mem64[stack + frame.old_vmo]       // screen_log_w

                        a4:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                        if a4:32 == proto.ANCHOR_TOP then
                            t1 = 0
                            mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                        elseif a4:32 == proto.ANCHOR_BOTTOM then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            if t0 <u a2 then
                                t1 := a2
                                t1 -= t0
                                t1 >>= 1
                            else
                                t1 = 0
                                mem32[slotp + pstate.SurfaceSlot.width] = a2:32
                            end
                            mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            t1 := a3
                            if t1 >u t0 then
                                t1 -= t0
                            else
                                t1 = 0
                            end
                            mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                        else
                            // ANCHOR_OVERLAY centered
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            t1 := a2
                            if t1 >u t0 then
                                t1 -= t0
                                t1 >>= 1
                            else
                                t1 = 0
                            end
                            mem32[slotp + pstate.SurfaceSlot.x] = t1:32
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            t1 := a3
                            if t1 >u t0 then
                                t1 -= t0
                                t1 >>= 1
                            else
                                t1 = 0
                            end
                            mem32[slotp + pstate.SurfaceSlot.y] = t1:32
                        end
                    elseif a1:32 == proto.ROLE_POPOVER then
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.parent_id]
                        if a0 ~= 0 then
                            invoke pstate.find_slot_by_id
                            if r0 >=s 0 then
                                a0 := r0
                                invoke pstate.slot_ptr
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.x]
                                t1:32 = mem32[r0 + pstate.SurfaceSlot.y]
                            else
                                t0 = 0
                                t1 = 0
                            end
                        else
                            t0 = 0
                            t1 = 0
                        end
                        a2:32 = mem32[slotp + pstate.SurfaceSlot.anchor]
                        a3:32 = mem32[slotp + pstate.SurfaceSlot.exclusive_zone]
                        a2 += t0
                        a3 += t1
                        mem32[slotp + pstate.SurfaceSlot.x] = a2:32
                        mem32[slotp + pstate.SurfaceSlot.y] = a3:32
                    else
                        // ROLE_WINDOW / ROLE_DIALOG: center in work area with gentle cascade
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.work_x]
                        a1:32 = mem32[t0 + pstate.CompositorState.work_y]
                        a2:32 = mem32[t0 + pstate.CompositorState.work_w]
                        a3:32 = mem32[t0 + pstate.CompositorState.work_h]
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        if a2 >u t0 then
                            a2 -= t0
                            a2 >>= 1
                            a0 += a2
                        end
                        if a3 >u t1 then
                            a3 -= t1
                            a3 >>= 1
                            a1 += a3
                        end
                        // Slight cascade for multiple windows ((surface_id - 1) & 3) * 24
                        a4:32 = mem32[slotp + pstate.SurfaceSlot.surface_id]
                        a4 -= 1
                        a4 &= 3
                        t0 = 24
                        a4 *= t0
                        a0 += a4
                        a1 += a4
                        mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                        mem32[slotp + pstate.SurfaceSlot.y] = a1:32
                        mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                        mem32[slotp + pstate.SurfaceSlot.saved_y] = a1:32
                    end

                    // Log `[porygon] opened <title>\n`
                    addr @a0, str_opened_pfx
                    invoke pstate.log_cstr
                    a0 := slotp
                    a0 += pstate.SurfaceSlot.title
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                    invoke pstate.log_bytes
                    addr @a0, str_nl
                    invoke pstate.log_cstr

                    // Focus windows/dialogs/key-grab surfaces; send initial EVENT_CONFIGURED
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.role]
                    a2 = 0
                    if a1:32 == proto.ROLE_WINDOW then
                        a2 = 1
                    elseif a1:32 == proto.ROLE_DIALOG then
                        a2 = 1
                    else
                        a1:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                        a1 &= proto.FLAG_KEY_GRAB
                        if a1 ~= 0 then
                            a2 = 1
                        end
                    end
                    if a2 ~= 0 then
                        a0 := sidx
                        invoke inp.set_focus
                    else
                        a0 := slotp
                        invoke pstate.send_configure
                        invoke pstate.broadcast_window_list
                    end

                // ---- MSG_ATTACH_BUFFERS ----
                elseif kind == proto.MSG_ATTACH_BUFFERS then
                    if blen <u proto.AttachBuffersRequest.SIZE then
                        goto .drop_rx_h
                    end
                    if rxh == 0 then
                        goto .loop
                    end
                    a0:32 = mem32[a5 + proto.AttachBuffersRequest.width]
                    a1:32 = mem32[a5 + proto.AttachBuffersRequest.height]
                    a2:32 = mem32[a5 + proto.AttachBuffersRequest.stride_bytes]
                    a3:32 = mem32[a5 + proto.AttachBuffersRequest.buffer_count]
                    a4:32 = mem32[a5 + proto.AttachBuffersRequest.pixel_format]

                    if a0 == 0 then
                        goto .drop_rx_h
                    end
                    if a1 == 0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 7680
                    if a0 >u t0 then
                        goto .drop_rx_h
                    end
                    movi @t0, 4320
                    if a1 >u t0 then
                        goto .drop_rx_h
                    end
                    t0 := a0
                    t0 <<= 2
                    if a2 <u t0 then
                        goto .drop_rx_h
                    end
                    if a3 == 0 then
                        goto .drop_rx_h
                    end
                    if a3 >u 2 then
                        goto .drop_rx_h
                    end
                    if a4 >u proto.PIXEL_ARGB8888_PREMUL then
                        goto .drop_rx_h
                    end

                    // Compute required VMO mapping size & validate slot_stride
                    t0 := a1
                    t0 *= a2                    // frame_bytes = height * stride_bytes
                    t1 = mem64[a5 + proto.AttachBuffersRequest.slot_stride]
                    if a3 == 2 then
                        if t1 <u t0 then
                            goto .drop_rx_h
                        end
                        t0 += t1                // total_bytes = slot_stride + frame_bytes
                    end
                    t0 += 4095
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    mem64[stack + frame.map_b] = t0

                    // Map transferred RO VmObj into Porygon's VmSpace (validates kernel VMO size!)
                    movi @a0, pstate.HANDLE_SELF_SPACE
                    a1 = 0
                    a2 := rxh
                    a3 = 0
                    a4 := t0
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .drop_rx_h
                    end

                    // Replace any unpromoted pending VMO safely
                    t0 = mem64[slotp + pstate.SurfaceSlot.pend_vmo]
                    if t0 ~= 0 then
                        mem64[stack + frame.old_va] = r0
                        a0 := t0
                        a1 = mem64[slotp + pstate.SurfaceSlot.pend_va]
                        a2 = mem64[slotp + pstate.SurfaceSlot.pend_map_bytes]
                        invoke pstate.unmap_and_close_vmo
                        r0 = mem64[stack + frame.old_va]
                    end

                    // Stage into pending slot (promoted atomically on next MSG_PRESENT)
                    addr @a5, rx_msg_buf
                    mem64[slotp + pstate.SurfaceSlot.pend_vmo] = rxh
                    mem64[slotp + pstate.SurfaceSlot.pend_va] = r0
                    t0 = mem64[stack + frame.map_b]
                    mem64[slotp + pstate.SurfaceSlot.pend_map_bytes] = t0
                    t0 = mem64[a5 + proto.AttachBuffersRequest.slot_stride]
                    mem64[slotp + pstate.SurfaceSlot.pend_slot_stride] = t0
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.width]
                    mem32[slotp + pstate.SurfaceSlot.pend_width] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.height]
                    mem32[slotp + pstate.SurfaceSlot.pend_height] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.stride_bytes]
                    mem32[slotp + pstate.SurfaceSlot.pend_stride_bytes] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.buffer_count]
                    mem32[slotp + pstate.SurfaceSlot.pend_buf_count] = t0:32
                    t0:32 = mem32[a5 + proto.AttachBuffersRequest.pixel_format]
                    mem32[slotp + pstate.SurfaceSlot.pend_pixel_fmt] = t0:32
                    t0 = 1
                    mem32[slotp + pstate.SurfaceSlot.pend_ready] = t0:32
                    rxh = 0                     // ownership transferred to pend_vmo!

                // ---- MSG_PRESENT ----
                elseif kind == proto.MSG_PRESENT then
                    if blen <u proto.PresentRequest.SIZE then
                        goto .drop_rx_h
                    end
                    t0 = 0
                    mem64[stack + frame.pool_chg] = t0

                    // Atomically promote pending pool -> active pool, then free OLD active pool!
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.pend_ready]
                    if t0:32 ~= 0 then
                        t1 = mem64[slotp + pstate.SurfaceSlot.act_vmo]
                        mem64[stack + frame.old_vmo] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.act_va]
                        mem64[stack + frame.old_va] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.act_map_bytes]
                        mem64[stack + frame.old_mb] = t1

                        // Promote pending -> active
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_vmo]
                        mem64[slotp + pstate.SurfaceSlot.act_vmo] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_va]
                        mem64[slotp + pstate.SurfaceSlot.act_va] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_map_bytes]
                        mem64[slotp + pstate.SurfaceSlot.act_map_bytes] = t1
                        t1 = mem64[slotp + pstate.SurfaceSlot.pend_slot_stride]
                        mem64[slotp + pstate.SurfaceSlot.act_slot_stride] = t1
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_width]
                        mem32[slotp + pstate.SurfaceSlot.act_width] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_height]
                        mem32[slotp + pstate.SurfaceSlot.act_height] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_stride_bytes]
                        mem32[slotp + pstate.SurfaceSlot.act_stride_bytes] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_buf_count]
                        mem32[slotp + pstate.SurfaceSlot.act_buf_count] = t1:32
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.pend_pixel_fmt]
                        mem32[slotp + pstate.SurfaceSlot.act_pixel_fmt] = t1:32

                        t1 = 0
                        mem64[slotp + pstate.SurfaceSlot.pend_vmo] = t1
                        mem64[slotp + pstate.SurfaceSlot.pend_va] = t1
                        mem64[slotp + pstate.SurfaceSlot.pend_map_bytes] = t1
                        mem32[slotp + pstate.SurfaceSlot.pend_ready] = t1:32

                        // Now safely unmap & close the old active VMO
                        a0 = mem64[stack + frame.old_vmo]
                        a1 = mem64[stack + frame.old_va]
                        a2 = mem64[stack + frame.old_mb]
                        invoke pstate.unmap_and_close_vmo

                        t1 = 1
                        mem64[stack + frame.pool_chg] = t1
                    end

                    t0 = mem64[slotp + pstate.SurfaceSlot.act_va]
                    if t0 == 0 then
                        goto .drop_rx_h
                    end
                    addr @a5, rx_msg_buf
                    a0:32 = mem32[a5 + proto.PresentRequest.slot]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.act_buf_count]
                    if a0:32 >=u a1:32 then
                        goto .drop_rx_h
                    end

                    t0:32 = mem32[slotp + pstate.SurfaceSlot.has_presented]
                    if t0:32 == 0 then
                        t1 = 1
                        mem64[stack + frame.pool_chg] = t1
                    end
                    mem32[slotp + pstate.SurfaceSlot.act_slot_idx] = a0:32
                    a0:32 = mem32[a5 + proto.Header.serial]
                    mem32[slotp + pstate.SurfaceSlot.last_frame_serial] = a0:32
                    t0 = 1
                    mem32[slotp + pstate.SurfaceSlot.has_presented] = t0:32
                    mem32[slotp + pstate.SurfaceSlot.pending_notify] = t0:32

                    // Record inline DamageRect[0..16] or full surface dirty rect
                    a1:32 = mem32[a5 + proto.PresentRequest.damage_count]
                    mem64[stack + frame.dmg_cnt] = a1
                    t0 = mem64[stack + frame.pool_chg]
                    if t0 ~= 0 then
                        goto .dirty_full_surf
                    end
                    if a1 == 0 then
                        goto .dirty_full_surf
                    end
                    if a1 >u proto.MAX_DAMAGE_RECTS then
                        goto .dirty_full_surf
                    end
                    t0 := a1
                    t0 <<= 4
                    t0 += proto.PresentRequest.SIZE
                    if blen <u t0 then
                        goto .dirty_full_surf
                    end

                    // Compute surface physical origin for translating buffer-local DamageRects
                    addr @t0, pstate.comp
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    if_arch x86
                        movsxd @a0, @a0:32
                    elseif_arch aarch64
                        sxtw @a0, @a0:32
                    end
                    invoke math.scale_q16
                    mem64[stack + frame.surf_px_x] = r0

                    addr @t0, pstate.comp
                    a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    if_arch x86
                        movsxd @a0, @a0:32
                    elseif_arch aarch64
                        sxtw @a0, @a0:32
                    end
                    invoke math.scale_q16
                    mem64[stack + frame.surf_px_y] = r0

                    t0 = 0
                    mem64[stack + frame.dmg_i] = t0
                    t1 = mem64[stack + frame.dmg_cnt]
                    while t0 <u t1 do
                        a4 := t0
                        a4 <<= 4
                        a4 += proto.PresentRequest.SIZE
                        addr @t1, rx_msg_buf
                        a4 += t1
                        a0:32 = mem32[a4 + proto.DamageRect.x]
                        t1 = mem64[stack + frame.surf_px_x]
                        a0 += t1
                        a1:32 = mem32[a4 + proto.DamageRect.y]
                        t1 = mem64[stack + frame.surf_px_y]
                        a1 += t1
                        a2:32 = mem32[a4 + proto.DamageRect.width]
                        a3:32 = mem32[a4 + proto.DamageRect.height]
                        invoke pstate.add_dirty_px
                        t0 = mem64[stack + frame.dmg_i]
                        t0 += 1
                        mem64[stack + frame.dmg_i] = t0
                        t1 = mem64[stack + frame.dmg_cnt]
                    end
                    goto .drop_rx_h

                .dirty_full_surf:
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    a4 = pstate.SHADOW_MARGIN_PT
                    invoke pstate.add_dirty_logical

                // ---- MSG_SET_TITLE ----
                elseif kind == proto.MSG_SET_TITLE then
                    if blen >=u proto.TitleRequest.SIZE then
                        a0:32 = mem32[a5 + proto.TitleRequest.title_len]
                        if a0 >u 47 then
                            a0 = 47
                        end
                        mem32[slotp + pstate.SurfaceSlot.title_len] = a0:32
                        a2 := a5
                        a2 += proto.TitleRequest.title
                        a3 := slotp
                        a3 += pstate.SurfaceSlot.title
                        a1 = 0
                        while a1 <u a0 do
                            t0 = mem8[a2 + a1]
                            mem8[a3 + a1] = t0
                            a1 += 1
                        end
                        t0 = 0
                        mem8[a3 + a1] = t0
                        invoke pstate.broadcast_window_list
                    end

                // ---- MSG_BEGIN_MOVE (strictly validated against live press_serial!) ----
                elseif kind == proto.MSG_BEGIN_MOVE then
                    a0:32 = mem32[a5 + proto.Header.serial]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                    a2 &= 1
                    a3:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if a0 == 0 then
                        goto .bad_move
                    end
                    if a0:32 ~= a1:32 then
                        goto .bad_move
                    end
                    if a2 == 0 then
                        goto .bad_move
                    end
                    if a3 ~= pstate.GRAB_NONE then
                        goto .bad_move
                    end

                    // If maximized/tiled, restore saved size around cursor before starting drag
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    a3 := a2
                    movi @t1, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    a3 &= t1
                    if a3 ~= 0 then
                        a0 := sidx
                        a1 = proto.REQUEST_RESTORE
                        invoke inp.apply_window_state
                    end

                    addr @t0, pstate.comp
                    t1 = pstate.GRAB_MOVE
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.grab_slot] = sidx:32
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.grab_edges] = t1:32
                    addr @a5, rx_msg_buf
                    t1:32 = mem32[a5 + proto.Header.serial]
                    mem32[t0 + pstate.CompositorState.grab_serial] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                    mem32[t0 + pstate.CompositorState.grab_start_px_x] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                    mem32[t0 + pstate.CompositorState.grab_start_px_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    mem32[t0 + pstate.CompositorState.grab_orig_x] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    mem32[t0 + pstate.CompositorState.grab_orig_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    mem32[t0 + pstate.CompositorState.grab_orig_w] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    mem32[t0 + pstate.CompositorState.grab_orig_h] = t1:32
                    goto .drop_rx_h

                .bad_move:
                    addr @a0, str_rej_move
                    invoke pstate.log_cstr

                // ---- MSG_BEGIN_RESIZE (strictly validated against live press_serial & 8-edge mask!) ----
                elseif kind == proto.MSG_BEGIN_RESIZE then
                    a0:32 = mem32[a5 + proto.Header.serial]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                    a4:32 = mem32[a5 + proto.Header.aux]
                    a4 &= 0x0F
                    addr @t0, pstate.comp
                    a2:32 = mem32[t0 + pstate.CompositorState.btn_mask]
                    a2 &= 1
                    a3:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                    if a0 == 0 then
                        goto .bad_resize
                    end
                    if a0:32 ~= a1:32 then
                        goto .bad_resize
                    end
                    if a2 == 0 then
                        goto .bad_resize
                    end
                    if a3 ~= pstate.GRAB_NONE then
                        goto .bad_resize
                    end
                    if a4 == 0 then
                        goto .bad_resize
                    end
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                    t1 &= proto.FLAG_RESIZABLE
                    if t1 == 0 then
                        goto .bad_resize
                    end

                    t1 = pstate.GRAB_RESIZE
                    mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                    mem32[t0 + pstate.CompositorState.grab_slot] = sidx:32
                    mem32[t0 + pstate.CompositorState.grab_edges] = a4:32
                    mem32[t0 + pstate.CompositorState.grab_serial] = a0:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                    mem32[t0 + pstate.CompositorState.grab_start_px_x] = t1:32
                    t1:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                    mem32[t0 + pstate.CompositorState.grab_start_px_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    mem32[t0 + pstate.CompositorState.grab_orig_x] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    mem32[t0 + pstate.CompositorState.grab_orig_y] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    mem32[t0 + pstate.CompositorState.grab_orig_w] = t1:32
                    t1:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    mem32[t0 + pstate.CompositorState.grab_orig_h] = t1:32

                    t1:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t1 |= proto.STATE_RESIZING
                    mem32[slotp + pstate.SurfaceSlot.states] = t1:32
                    goto .drop_rx_h

                .bad_resize:
                    addr @a0, str_rej_resize
                    invoke pstate.log_cstr

                // ---- MSG_REQUEST_STATE ----
                elseif kind == proto.MSG_REQUEST_STATE then
                    a0 := sidx
                    a1:32 = mem32[a5 + proto.Header.aux]
                    invoke inp.apply_window_state

                // ---- MSG_SET_PANEL_ZONE ----
                elseif kind == proto.MSG_SET_PANEL_ZONE then
                    a0:32 = mem32[a5 + proto.Header.aux]
                    a1 := a0
                    a1 &= 0xFFFF
                    mem32[slotp + pstate.SurfaceSlot.exclusive_zone] = a1:32
                    a0 >>= 16
                    a0 &= 1
                    mem32[slotp + pstate.SurfaceSlot.panel_visible] = a0:32
                    invoke pstate.recompute_work_area
                    invoke pstate.mark_full_repaint

                // ---- MSG_CLOSE ----
                elseif kind == proto.MSG_CLOSE then
                    addr @a0, str_closed_pfx
                    invoke pstate.log_cstr
                    a0 := slotp
                    a0 += pstate.SurfaceSlot.title
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                    invoke pstate.log_bytes
                    addr @a0, str_nl
                    invoke pstate.log_cstr

                    if rxh ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a1 := rxh
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        rxh = 0
                    end
                    a0 := sidx
                    invoke pstate.cleanup_surface
                    goto .done
                end

            .drop_rx_h:
                if rxh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := rxh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                goto .loop
            .done:
            end
            ret
        end

    // ---- Entry Point ----
    align 4
    _start:
        do
            let ev_cnt @ abi.s0, ev_i @ abi.s1, ev_p @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Initialize default compositor state
            addr @t0, pstate.comp
            t1 = color.THEME_LIGHT
            mem32[t0 + pstate.CompositorState.theme] = t1:32
            t1 = color.ACCENT_BLUE
            mem32[t0 + pstate.CompositorState.accent] = t1:32
            movi @t1, math.SCALE_ONE
            mem32[t0 + pstate.CompositorState.scale_q16] = t1:32
            t1 = pstate.DEFAULT_WORKSPACES
            mem32[t0 + pstate.CompositorState.workspace_count] = t1:32
            t1 = 1
            mem32[t0 + pstate.CompositorState.next_surface_id] = t1:32
            mem32[t0 + pstate.CompositorState.next_config_serial] = t1:32
            mem32[t0 + pstate.CompositorState.next_z_order] = t1:32
            mem32[t0 + pstate.CompositorState.next_press_serial] = t1:32
            t1 = pstate.SLOT_NONE
            mem32[t0 + pstate.CompositorState.focused_slot] = t1:32
            mem32[t0 + pstate.CompositorState.hover_slot] = t1:32
            mem32[t0 + pstate.CompositorState.grab_slot] = t1:32

            // 2. Probe optional handles & create master Port
            invoke init_optional_handles

            // 3. Bring up display scanout + backing VMOs
            invoke init_display
            if r0 == 0 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end

            // Center initial pointer & compute initial work area
            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
            t1 >>= 1
            mem32[t0 + pstate.CompositorState.pointer_px_x] = t1:32
            t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
            t1 >>= 1
            mem32[t0 + pstate.CompositorState.pointer_px_y] = t1:32
            invoke pstate.recompute_work_area

            // 4. Decode wallpaper & render GVEC v1 vector cursor
            invoke comp.load_wallpaper_for_theme
            invoke comp.render_cursor_bitmap

            // 5. Initial full composition & present
            invoke pstate.mark_full_repaint
            invoke comp.compose_and_present

            // 6. Emit ready beacon: `[porygon] ready WxH scale=65536\n`
            addr @a0, str_ready_pfx
            invoke pstate.log_cstr
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.screen_w]
            invoke pstate.log_u64_dec
            addr @a0, str_x
            invoke pstate.log_cstr
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
            invoke pstate.log_u64_dec
            addr @a0, str_scale_eq
            invoke pstate.log_cstr
            addr @t0, pstate.comp
            a0:32 = mem32[t0 + pstate.CompositorState.scale_q16]
            invoke pstate.log_u64_dec
            addr @a0, str_nl
            invoke pstate.log_cstr

            // 7. 0% Idle CPU Single-Port Event Loop
        .event_loop:
            a0 = sc.SYS_PORT_WAIT
            addr @t0, pstate.comp
            a1 = mem64[t0 + pstate.CompositorState.port_h]
            addr @a2, port_ev_buf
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
                addr @t0, port_ev_buf
                ev_p += t0

                a0 = mem64[ev_p + ipc.PortEvent.user_key]
                a1 = mem16[ev_p + ipc.PortEvent.kind]

                if a0 == pstate.KEY_SHELL then
                    invoke handle_shell_messages
                elseif a0 == pstate.KEY_INPUT then
                    invoke inp.drain_hardware_input
                elseif a0 == pstate.KEY_PRESENT then
                    if a1 == ipc.PORT_EV_BUF_RELEASE then
                        addr @t0, pstate.comp
                        t1 = 0
                        mem32[t0 + pstate.CompositorState.present_in_flight] = t1:32
                    end
                elseif a0 == pstate.KEY_RETRY_TIMER then
                    addr @t0, pstate.comp
                    t1 = 0
                    mem32[t0 + pstate.CompositorState.retry_timer_armed] = t1:32
                elseif a0 >=u pstate.KEY_CLIENT_BASE then
                    a0 -= pstate.KEY_CLIENT_BASE
                    if a0 <u pstate.MAX_SURFACES then
                        invoke handle_client_messages
                    end
                end
                ev_i += 1
            end

            // Compose & submit 2-credit scanout if any damage accumulated and scanout slot is free
            invoke comp.compose_and_present
            goto .event_loop
        end

    emit usys.text
    emit codec.text
    emit deflate.text
    emit png.text
    emit blit.text
    emit math.text
    emit color.text
    emit surface.text
    emit effects.text
    emit vector.text
    emit pstate.text
    emit comp.text
    emit inp.text
end
