// user/rayquaza/pelipper/pelipper.asm — Pelipper Standalone 1:1 elementary OS 8 Floating Frosted Dock (`pelipper.gex`)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X GEX_KIND_USER, 0% Idle CPU Single-Port Loop.
//
// Pre-Wired Handles (from rayquaza.gex):
//   Slot 0..2: Self Proc / Self VmSpace / Self Job
//   Slot 3:    HANDLE_WINDOW    (ChannelEnd to porygon.gex)
//   Slot 4:    HANDLE_FONTS     (optional RO VmObj of fonts.gfnt)
//   Slot 5:    HANDLE_ICONS     (RO VmObj of icons.gvp / core_icons.gvp)
//   Slot 7:    HANDLE_SHELL_CTL (ChannelEnd to rayquaza.gex)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surf
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/vector.asm" as vec
import "user/lib/rayquaza/protocol.asm" as proto
import "user/lib/rayquaza/client.asm" as window
import "user/rayquaza/pelipper/pelipper_core.asm" as core

if_arch x86
    bits 64
end

export _start

HANDLE_SHELL_CTL = (1 << 16) | 7

KEY_WINDOW       = 1
KEY_SHELL        = 2

GVP2_MAGIC_LE    = 0x32505647
VEC_SCRATCH_CAP  = 524288

struct HostState, layout=c
    port_h:         u64         // +0x00
    has_shell:      u32         // +0x08
    _pad0:          u32         // +0x0C
    icons_va:       u64         // +0x10
    icons_len:      u64         // +0x18
    vmo_h:          u64         // +0x20
    vmo_va:         u64         // +0x28
    vmo_bytes:      u64         // +0x30
    slot_stride:    u64         // +0x38
    old_vmo_h:      u64         // +0x40
    old_vmo_va:     u64         // +0x48
    old_vmo_bytes:  u64         // +0x50
    native_w:       u32         // +0x58
    native_h:       u32         // +0x5C
    config_serial:  u32         // +0x60
    pool_gen:       u32         // +0x64
    frame_seq:      u32         // +0x68
    cur_slot:       u32         // +0x6C
    should_exit:    u32         // +0x70
    wait_configure: u32         // +0x74  1 while awaiting EVENT_CONFIGURED after MSG_OPEN resize
end
assert HostState.SIZE == 0x78
assert HostState.ALIGN == 8

// ============================================================================
// Read-Only Data
// ============================================================================

region rodata, alloc, align=8
    str_title:  byte "Pelipper", 0
    str_app_id: byte "groudon.pelipper", 0

    emit codec.rodata
    emit deflate.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vec.rodata
    emit core.rodata
end

// ============================================================================
// Zero-Initialized BSS State
// ============================================================================

region bss, write, nobits, align=16
    hst:          reserve u8[HostState.SIZE]
    dstate:       reserve u8[core.DockState.SIZE]
    act_buf:      reserve u8[core.Action.SIZE]
    ren_env:      reserve u8[core.RenderEnv.SIZE]
    blit_surf:    reserve u8[blit.BlitSurface.SIZE]
    open_req:     reserve u8[proto.OpenRequest.SIZE]
    rx_buf:       reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    rx_handle:    reserve u64
    tx_buf:       reserve u8[128]
    port_evs:     reserve u8[8 * ipc.PortEvent.SIZE]
    vec_scratch:  reserve u8[VEC_SCRATCH_CAP]
end

// ============================================================================
// Executable Code
// ============================================================================

region text, exec, align=16

    // free_vmo(vmo_h, va, bytes)
    align 4
    free_vmo:
        do
            let vh @ abi.s0, va @ abi.s1, bytes @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                vh := a0
                va := a1
                bytes := a2
                if va ~= 0 then
                    if bytes ~= 0 then
                        a0 = sc.SYS_VM_UNMAP
                        movi @a1, proto.HANDLE_SELF_SPACE
                        a2 := va
                        a3 := bytes
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                end
                if vh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end
            ret
        end

    // map_icons_pack() -> (ret0=va, ret1=total_bytes)
    align 4
    map_icons_pack:
        do
            let va0 @ abi.s0, tot @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                a0 = sc.SYS_HANDLE_INSPECT
                movi @a1, proto.HANDLE_ICONS
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_VMOBJ then
                    goto .fail
                end

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                movi @a2, proto.HANDLE_ICONS
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .fail
                end
                va0 := r0

                t0:32 = mem32[va0 + 0]
                movi @t1, GVP2_MAGIC_LE
                if t0:32 ~= t1:32 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, proto.HANDLE_SELF_SPACE
                    a2 := va0
                    movi @a3, typ.PAGE_SIZE
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .fail
                end

                tot:32 = mem32[va0 + 24]
                a0 = sc.SYS_VM_UNMAP
                movi @a1, proto.HANDLE_SELF_SPACE
                a2 := va0
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                if tot <u 32 then
                    goto .fail
                end
                movi @t0, 16777216
                if tot >u t0 then
                    goto .fail
                end

                a4 := tot
                a4 += 4095
                movi @t0, typ.PAGE_MASK
                a4 &= t0
                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                movi @a2, proto.HANDLE_ICONS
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

    // send_dock_open(width_pt) — opens or resizes Pelipper's centered floating frosted capsule
    align 4
    send_dock_open:
        do
            let w_pt @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                w_pt:32 := a0:32

                addr @t0, open_req
                a0 = 0
                t1 = 0
                while a0 <u proto.OpenRequest.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end

                t1 = proto.ROLE_PANEL
                mem32[t0 + proto.OpenRequest.role] = t1:32
                t1 = proto.ANCHOR_BOTTOM
                mem32[t0 + proto.OpenRequest.anchor] = t1:32
                t1 = 0
                mem32[t0 + proto.OpenRequest.exclusive_zone] = t1:32
                t1 = core.DOCK_RADIUS_PT
                mem32[t0 + proto.OpenRequest.corner_radius] = t1:32
                mem32[t0 + proto.OpenRequest.width] = w_pt:32
                t1 = core.DOCK_HEIGHT_PT
                mem32[t0 + proto.OpenRequest.height] = t1:32
                mem32[t0 + proto.OpenRequest.min_width] = w_pt:32
                mem32[t0 + proto.OpenRequest.min_height] = t1:32

                movi @t1, proto.FLAG_PREMUL_ALPHA | proto.FLAG_ROUNDED_CLIP | proto.FLAG_BACKDROP_BLUR
                mem32[t0 + proto.OpenRequest.surface_flags] = t1:32

                // Copy "Pelipper" (8 bytes)
                t1 = 8
                mem32[t0 + proto.OpenRequest.title_len] = t1:32
                addr @a1, str_title
                a2 := t0
                a2 += proto.OpenRequest.title
                a0 = 0
                while a0 <u 8 do
                    t1 = mem8[a1 + a0]
                    mem8[a2 + a0] = t1
                    a0 += 1
                end

                // Copy "groudon.pelipper" (16 bytes)
                t1 = 16
                mem32[t0 + proto.OpenRequest.app_id_len] = t1:32
                addr @a1, str_app_id
                a2 := t0
                a2 += proto.OpenRequest.app_id
                a0 = 0
                while a0 <u 16 do
                    t1 = mem8[a1 + a0]
                    mem8[a2 + a0] = t1
                    a0 += 1
                end

                movi @a0, proto.HANDLE_WINDOW
                addr @a1, open_req
                invoke window.open

                addr @t0, hst
                t1 = 1
                mem32[t0 + HostState.wait_configure] = t1:32
            end
            ret
        end

    // ensure_pool_size(native_w, native_h) -> ret0 = 1 ok, 0 fail
    align 4
    ensure_pool_size:
        do
            let nw @ abi.s0, nh @ abi.s1, sstride @ abi.s2, total_b @ abi.s3, new_vmo @ abi.s4, new_va @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(areq: u8[proto.AttachBuffersRequest.SIZE]), align 16
                nw:32 := a0:32
                nh:32 := a1:32
                if nw == 0 then
                    nw = 320
                end
                if nh == 0 then
                    nh = 66
                end

                addr @t0, hst
                t1 = mem64[t0 + HostState.vmo_va]
                if t1 ~= 0 then
                    a0:32 = mem32[t0 + HostState.native_w]
                    a1:32 = mem32[t0 + HostState.native_h]
                    if a0:32 == nw:32 then
                        if a1:32 == nh:32 then
                            r0 = 1
                            goto .done
                        end
                    end
                end

                sstride := nw
                sstride <<= 2
                sstride *= nh
                sstride += 4095
                movi @t0, typ.PAGE_MASK
                sstride &= t0
                total_b := sstride
                total_b <<= 1

                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 := total_b
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                new_vmo := r0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := new_vmo
                a3 = 0
                a4 := total_b
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 := new_vmo
                    a1 = 0
                    a2 = 0
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end
                new_va := r0

                addr @t0, hst
                t1:32 = mem32[t0 + HostState.pool_gen]
                t1 += 1
                mem32[t0 + HostState.pool_gen] = t1:32

                addr_stack @a2, frame.areq
                a0 = 0
                mem64[a2 + 0] = a0
                mem64[a2 + 8] = a0
                mem32[a2 + proto.AttachBuffersRequest.width] = nw:32
                mem32[a2 + proto.AttachBuffersRequest.height] = nh:32
                a0 := nw
                a0 <<= 2
                mem32[a2 + proto.AttachBuffersRequest.stride_bytes] = a0:32
                a0 = 2
                mem32[a2 + proto.AttachBuffersRequest.buffer_count] = a0:32
                mem64[a2 + proto.AttachBuffersRequest.slot_stride] = sstride
                a0 = proto.PIXEL_ARGB8888_PREMUL
                mem32[a2 + proto.AttachBuffersRequest.pixel_format] = a0:32
                mem32[a2 + proto.AttachBuffersRequest.pool_generation] = t1:32

                movi @a0, proto.HANDLE_WINDOW
                a1 := new_vmo
                invoke window.attach_buffers
                if r0 ~= err.OK then
                    a0 := new_vmo
                    a1 := new_va
                    a2 := total_b
                    invoke free_vmo
                    r0 = 0
                    goto .done
                end

                addr @t0, hst
                a0 = mem64[t0 + HostState.old_vmo_h]
                a1 = mem64[t0 + HostState.old_vmo_va]
                a2 = mem64[t0 + HostState.old_vmo_bytes]
                if a0 ~= 0 then
                    invoke free_vmo
                    addr @t0, hst
                end
                t1 = mem64[t0 + HostState.vmo_h]
                mem64[t0 + HostState.old_vmo_h] = t1
                t1 = mem64[t0 + HostState.vmo_va]
                mem64[t0 + HostState.old_vmo_va] = t1
                t1 = mem64[t0 + HostState.vmo_bytes]
                mem64[t0 + HostState.old_vmo_bytes] = t1

                mem64[t0 + HostState.vmo_h] = new_vmo
                mem64[t0 + HostState.vmo_va] = new_va
                mem64[t0 + HostState.vmo_bytes] = total_b
                mem64[t0 + HostState.slot_stride] = sstride
                mem32[t0 + HostState.native_w] = nw:32
                mem32[t0 + HostState.native_h] = nh:32
                t1 = 0
                mem32[t0 + HostState.cur_slot] = t1:32
                r0 = 1
            .done:
            end
            ret
        end

    // dispatch_action(act_ptr) — executes side effects returned by core.on_pointer / core.on_window_list / core.on_drop
    align 4
    dispatch_action:
        do
            let ap @ abi.s0, kind @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
                ap := a0
                kind:32 = mem32[ap + core.Action.kind]
                if kind == core.ACTION_NONE then
                    goto .done
                end

                if kind == core.ACTION_SET_VISIBILITY then
                    // Intellihide: MSG_SET_PANEL_ZONE(exclusive_zone=0 | (visible << 16))
                    a3:32 = mem32[ap + core.Action.visible]
                    a3 &= 1
                    a3 <<= 16
                    movi @a0, proto.HANDLE_WINDOW
                    a1 = proto.MSG_SET_PANEL_ZONE
                    a2 = 0
                    invoke window.send_header

                elseif kind == core.ACTION_RESIZE_DOCK then
                    a0:32 = mem32[ap + core.Action.width_pt]
                    invoke send_dock_open

                elseif kind == core.ACTION_ACTIVATE_WINDOW then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_ACTIVATE_WINDOW
                        a2 = 0
                        a3:32 = mem32[ap + core.Action.surface_id]
                        invoke window.send_header
                    end

                elseif kind == core.ACTION_TOGGLE_OVERVIEW then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        movi @a0, HANDLE_SHELL_CTL
                        a1 = proto.SHELL_TOGGLE_OVERVIEW
                        a2 = 0
                        a3 = 0
                        invoke window.send_header
                    end

                elseif kind == core.ACTION_LAUNCH_APP then
                    addr @t0, hst
                    t0:32 = mem32[t0 + HostState.has_shell]
                    if t0:32 ~= 0 then
                        addr @t0, tx_buf
                        a0 = 0
                        t1 = 0
                        while a0 <u proto.LaunchRequest.SIZE do
                            mem64[t0 + a0] = t1
                            a0 += 8
                        end
                        t1 = proto.SHELL_LAUNCH_APP
                        mem16[t0 + proto.Header.kind] = t1
                        t1 = proto.LaunchRequest.SIZE
                        mem32[t0 + proto.Header.size] = t1:32
                        a2:32 = mem32[ap + core.Action.path_len]
                        if a2 >u 63 then
                            a2 = 63
                        end
                        mem32[t0 + proto.LaunchRequest.path_len] = a2:32
                        a0 = 0
                        while a0 <u a2 do
                            a3 := ap
                            a3 += core.Action.path
                            t1 = mem8[a3 + a0]
                            a3 := t0
                            a3 += proto.LaunchRequest.path
                            mem8[a3 + a0] = t1
                            a0 += 1
                        end
                        movi @a0, HANDLE_SHELL_CTL
                        addr @a1, tx_buf
                        a2 = proto.LaunchRequest.SIZE
                        a3 = 0
                        invoke window.send_raw
                    end
                end
            .done:
            end
            ret
        end

    // paint_and_present()
    align 4
    paint_and_present:
        do
            let slot @ abi.s0, pix @ abi.s1, nw @ abi.s2, nh @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, hst
                pix = mem64[t0 + HostState.vmo_va]
                if pix == 0 then
                    goto .done
                end
                nw:32 = mem32[t0 + HostState.native_w]
                nh:32 = mem32[t0 + HostState.native_h]
                slot:32 = mem32[t0 + HostState.cur_slot]
                if slot ~= 0 then
                    t1 = mem64[t0 + HostState.slot_stride]
                    pix += t1
                end

                addr @a0, blit_surf
                a1 := pix
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.blit_surface_init

                addr @t0, ren_env
                addr @t1, blit_surf
                mem64[t0 + core.RenderEnv.surface] = t1
                addr @a0, hst
                t1 = mem64[a0 + HostState.icons_va]
                mem64[t0 + core.RenderEnv.icons_pack] = t1
                t1 = mem64[a0 + HostState.icons_len]
                mem64[t0 + core.RenderEnv.icons_len] = t1
                addr @t1, vec_scratch
                mem64[t0 + core.RenderEnv.scratch] = t1
                movi @t1, VEC_SCRATCH_CAP
                mem64[t0 + core.RenderEnv.scratch_len] = t1

                addr @a0, dstate
                addr @a1, ren_env
                invoke core.render

                addr @t0, dstate
                t1 = 0
                mem32[t0 + core.DockState.dirty] = t1:32

                addr @t0, hst
                a2:32 = mem32[t0 + HostState.frame_seq]
                a2 += 1
                mem32[t0 + HostState.frame_seq] = a2:32
                a3:32 = mem32[t0 + HostState.config_serial]

                movi @a0, proto.HANDLE_WINDOW
                a1 := slot
                a4 = 0
                a5 = 0
                invoke window.present_damage

                addr @t0, hst
                slot ^= 1
                mem32[t0 + HostState.cur_slot] = slot:32
            .done:
            end
            ret
        end

    // drain_window_events()
    align 4
    drain_window_events:
        do
            let blen @ abi.s0, kind @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, align 16
            .loop:
                movi @a0, proto.HANDLE_WINDOW
                addr @a1, rx_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.should_exit] = t1:32
                    goto .done
                end
                blen := r0

                addr @t0, rx_handle
                a1 = mem64[t0]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                if blen <u proto.Header.SIZE then
                    goto .loop
                end

                addr @t0, rx_buf
                kind = mem16[t0 + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen >=u proto.ConfigureEvent.SIZE then
                        a1:32 = mem32[t0 + proto.Header.serial]
                        addr @t1, hst
                        mem32[t1 + HostState.config_serial] = a1:32
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.ack_configure

                        addr @t0, rx_buf
                        addr @a0, dstate
                        a1:32 = mem32[t0 + proto.ConfigureEvent.width]
                        a2:32 = mem32[t0 + proto.ConfigureEvent.height]
                        a3:32 = mem32[t0 + proto.ConfigureEvent.scale_q16]
                        a4:32 = mem32[t0 + proto.ConfigureEvent.theme]
                        a5:32 = mem32[t0 + proto.ConfigureEvent.accent]
                        invoke core.on_configure

                        addr @t0, rx_buf
                        a0:32 = mem32[t0 + proto.ConfigureEvent.native_width]
                        a1:32 = mem32[t0 + proto.ConfigureEvent.native_height]
                        invoke ensure_pool_size
                        addr @t0, hst
                        t1 = 0
                        mem32[t0 + HostState.wait_configure] = t1:32
                    end

                elseif kind == proto.EVENT_POINTER then
                    if blen >=u proto.PointerEvent.SIZE then
                        addr @a0, dstate
                        a1:32 = mem32[t0 + proto.PointerEvent.kind]
                        a2:32 = mem32[t0 + proto.PointerEvent.x_q8]
                        a3:32 = mem32[t0 + proto.PointerEvent.y_q8]
                        a4:32 = mem32[t0 + proto.PointerEvent.button]
                        addr @a5, act_buf
                        invoke core.on_pointer
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                    end

                elseif kind == proto.EVENT_DROP then
                    if blen >u proto.DropEvent.SIZE then
                        a1:32 = mem32[t0 + proto.DropEvent.kind]
                        if a1:32 == 1 then
                            a2:32 = mem32[t0 + proto.DropEvent.payload_len]
                            t1 := blen
                            t1 -= proto.DropEvent.SIZE
                            if a2 >u t1 then
                                a2 := t1
                            end
                            addr @a0, dstate
                            addr @a1, rx_buf
                            a1 += proto.DropEvent.SIZE
                            addr @a3, act_buf
                            invoke core.on_drop
                            if r0 ~= core.ACTION_NONE then
                                addr @a0, act_buf
                                invoke dispatch_action
                            end
                        end
                    end

                elseif kind == proto.EVENT_BUFFER_RELEASED then
                    addr @t0, hst
                    a0 = mem64[t0 + HostState.old_vmo_h]
                    if a0 ~= 0 then
                        a1 = mem64[t0 + HostState.old_vmo_va]
                        a2 = mem64[t0 + HostState.old_vmo_bytes]
                        t1 = 0
                        mem64[t0 + HostState.old_vmo_h] = t1
                        mem64[t0 + HostState.old_vmo_va] = t1
                        mem64[t0 + HostState.old_vmo_bytes] = t1
                        invoke free_vmo
                    end

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.should_exit] = t1:32
                    goto .done
                end
                goto .loop
            .done:
            end
            ret
        end

    // drain_shell_events()
    align 4
    drain_shell_events:
        do
            let blen @ abi.s0, kind @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, align 16
            .loop:
                movi @a0, HANDLE_SHELL_CTL
                addr @a1, rx_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                addr @a3, rx_handle
                invoke window.receive_event
                if r1 ~= err.OK then
                    goto .done
                end
                blen := r0

                addr @t0, rx_handle
                a1 = mem64[t0]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                if blen <u proto.Header.SIZE then
                    goto .loop
                end
                addr @t0, rx_buf
                kind = mem16[t0 + proto.Header.kind]
                if kind == proto.SHELL_WINDOW_LIST then
                    if blen >=u proto.WindowListHeader.SIZE then
                        addr @a0, dstate
                        addr @a1, rx_buf
                        a2 := blen
                        addr @a3, act_buf
                        invoke core.on_window_list
                        if r0 ~= core.ACTION_NONE then
                            addr @a0, act_buf
                            invoke dispatch_action
                        end
                    end
                end
                goto .loop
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

            // 1. Initialize core Pelipper dock state
            addr @a0, dstate
            invoke core.init

            // 2. Map shared RO icons.gvp (Slot 5)
            invoke map_icons_pack
            if r0 ~= 0 then
                addr @t0, hst
                mem64[t0 + HostState.icons_va] = r0
                mem64[t0 + HostState.icons_len] = r1
            end

            // 3. Create single master Port & bind HANDLE_WINDOW + optional HANDLE_SHELL_CTL
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 32
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                invoke usys.u_syscall5
            end
            addr @t0, hst
            mem64[t0 + HostState.port_h] = r0

            a0 = sc.SYS_PORT_BIND
            a1 := r0
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, HANDLE_SHELL_CTL
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_CHANNEL_END then
                    addr @t0, hst
                    t1 = 1
                    mem32[t0 + HostState.has_shell] = t1:32
                    a0 = sc.SYS_PORT_BIND
                    a1 = mem64[t0 + HostState.port_h]
                    movi @a2, HANDLE_SHELL_CTL
                    a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                    a4 = KEY_SHELL
                    a5 = 0
                    invoke usys.u_syscall5
                end
            end

            // 4. Open ANCHOR_BOTTOM floating frosted capsule with Porygon
            addr @a0, dstate
            invoke core.desired_width_pt
            a0 := r0
            invoke send_dock_open

            // 5. 0%-Idle-CPU Single-Port Event Loop
        .event_loop:
            addr @t0, hst
            t1:32 = mem32[t0 + HostState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_clean
            end

            a0 = sc.SYS_PORT_WAIT
            a1 = mem64[t0 + HostState.port_h]
            addr @a2, port_evs
            a3 = 8
            a4 = 0                  // infinite wait: 0% idle CPU!
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .event_loop
            end

            ev_cnt := r0
            ev_i = 0
            while ev_i <u ev_cnt do
                ev_p := ev_i
                ev_p <<= 6          // PortEvent.SIZE == 64
                addr @t0, port_evs
                ev_p += t0
                a0 = mem64[ev_p + ipc.PortEvent.user_key]
                if a0 == KEY_WINDOW then
                    invoke drain_window_events
                elseif a0 == KEY_SHELL then
                    invoke drain_shell_events
                end
                ev_i += 1
            end

            addr @t0, hst
            t1:32 = mem32[t0 + HostState.wait_configure]
            if t1:32 == 0 then
                addr @t0, dstate
                t1:32 = mem32[t0 + core.DockState.dirty]
                if t1:32 ~= 0 then
                    invoke paint_and_present
                end
            end
            goto .event_loop

        .exit_clean:
            movi @a0, proto.HANDLE_WINDOW
            invoke window.close
            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            invoke usys.u_syscall5
        end

    emit usys.text
    emit codec.text
    emit deflate.text
    emit png.text
    emit blit.text
    emit math.text
    emit color.text
    emit surf.text
    emit effects.text
    emit vec.text
    emit window.text
    emit core.text
end
