// user/milotic/milotic.asm — Shared Milotic Kahlua App Runner (GEX_KIND_USER, 100% PIC, Strict W^X, Dual-Arch)
// Normative Specs: docs/spec/14-rayquaza-architecture.md & docs/spec/15-milotic-uiml-and-css.md
//
// Shared Read-Only Code, Independently Isolated Processes:
//   Each Kahlua `.app` instance executes in its own Proc, VmSpace, Job quota, Kahlua heap, and handle table.
//   Multiple Kahlua apps share ONLY this immutable, sealed RO `milotic.gex` executable VmObj.
//
// Standard Graphical App Handle Slots (Zero Ambient Authority):
//   Slot 0: Self Proc   | Slot 1: Self VmSpace | Slot 2: Self Job
//   Slot 3: HANDLE_WINDOW (private ChannelEnd to porygon.gex)
//   Slot 4: HANDLE_FONTS  (RO VmObj: fonts.gfnt — raw "GFNT" at +0 or u64-len prefixed at +8)
//   Slot 5: HANDLE_ICONS  (RO VmObj: icons.gvp / core_icons.gvp — raw "GVP2" at +0 or u64-len prefixed at +8)
//   Slot 6: HANDLE_BUNDLE (RO VmObj: .app GRD1 bundle — app.toml, view.uiml, optional style.css, main.lua, icon.gvec)
//   Slot 7: HANDLE_EXTRA  (optional: ChannelEnd for system_settings OR Dir for storage_folder)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "std/toml.asm" as toml
import "std/enc/codec.asm" as codec
import "std/compress/deflate.asm" as deflate
import "std/gfx/png.asm" as png
import "std/gfx/blit.asm" as blit
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/gfx/surface.asm" as surf
import "user/lib/gfx/blur_shadow.asm" as effects
import "user/lib/gfx/font.asm" as font
import "user/lib/gfx/vector.asm" as vec
import "user/lib/rayquaza/protocol.asm" as proto
import "user/lib/rayquaza/client.asm" as window
import "user/lib/milotic/types.asm" as mtypes
import "user/lib/milotic/uiml.asm" as muiml
import "user/lib/milotic/css.asm" as mcss
import "user/lib/milotic/layout.asm" as mlay
import "user/lib/milotic/render.asm" as mren
import "user/lib/milotic/milotic.asm" as milotic
import "kahlua/kahlua_lib.asm" as klua
import "user/milotic/runner_core.asm" as rcore

if_arch x86
    bits 64
end

export _start

// Single-Port event correlation keys
KEY_WINDOW       = 1
KEY_TOAST_TIMER  = 2

KAHLUA_OUT_CAP   = 2048
CALLBACK_BUF_CAP = 512
TOAST_TIMEOUT_NS = 3000000000

// ============================================================================
// OS Runtime State (small BSS; large arenas live in private RW VmObjs)
// ============================================================================

struct RuntimeState, layout=c
    port_h:          u64        // +0x00
    toast_timer_id:  u64        // +0x08
    arena_vmo_h:     u64        // +0x10  2.5 MiB Milotic arenas VmObj
    arena_va:        u64        // +0x18
    kheap_vmo_h:     u64        // +0x20  1 MiB isolated Kahlua heap VmObj
    kheap_va:        u64        // +0x28
    fonts_va:        u64        // +0x30  mapped RO fonts.gfnt
    fonts_map_len:   u64        // +0x38
    fonts_ready:     u32        // +0x40
    _pad0:           u32        // +0x44
    icons_va:        u64        // +0x48  mapped RO icons.gvp
    icons_map_len:   u64        // +0x50
    icons_data_ptr:  u64        // +0x58
    icons_data_len:  u64        // +0x60
    bundle_va:       u64        // +0x68  mapped RO .app GRD1 bundle
    bundle_map_len:  u64        // +0x70
    bundle_data_ptr: u64        // +0x78
    bundle_data_len: u64        // +0x80
    vmo_h:           u64        // +0x88  active double-buffered surface backing VmObj
    vmo_va:          u64        // +0x90
    vmo_bytes:       u64        // +0x98
    slot_stride:     u64        // +0xA0
    old_vmo_h:       u64        // +0xA8  deferred-free old pool (zero flicker)
    old_vmo_va:      u64        // +0xB0
    old_vmo_bytes:   u64        // +0xB8
    native_w:        u32        // +0xC0
    native_h:        u32        // +0xC4
    config_serial:   u32        // +0xC8
    pool_gen:        u32        // +0xCC
    frame_seq:       u32        // +0xD0
    cur_slot:        u32        // +0xD4
    fresh_pool:      u32        // +0xD8
    extra_kind:      u32        // +0xDC
end
assert RuntimeState.SIZE == 0xE0

// ============================================================================
// Read-Only Data (1:1 elementary system.css embedded ONCE — zero duplication!)
// ============================================================================

region rodata, alloc, align=16
    sys_css_start:
        incbin "assets/rayquaza/styles/system.css"
    sys_css_end:

    // Kahlua host native names
    str_ui_set_text:       byte "ui_set_text"
    str_ui_set_value:      byte "ui_set_value"
    str_ui_set_checked:    byte "ui_set_checked"
    str_ui_add_class:      byte "ui_add_class"
    str_ui_remove_class:   byte "ui_remove_class"
    str_ui_set_active:     byte "ui_set_active"
    str_ui_show_toast:     byte "ui_show_toast"
    str_ui_set_appearance: byte "ui_set_appearance"
    str_ui_sys_info:       byte "ui_sys_info"
    str_ui_list_dir:       byte "ui_list_dir"
    str_ui_close:          byte "ui_close"

    align 8
    emit deflate.rodata
    emit codec.rodata
    emit png.rodata
    emit math.rodata
    emit color.rodata
    emit vec.rodata
    emit mtypes.rodata
    emit muiml.rodata
    emit mcss.rodata
    emit mlay.rodata
    emit mren.rodata
    emit rcore.rodata
    emit klua.rodata
end

// ============================================================================
// Compact Per-Process BSS (< 24 KiB)
// ============================================================================

region bss, write, nobits, align=16
    rt:           reserve u8[RuntimeState.SIZE]
    runner:       reserve u8[rcore.RunnerState.SIZE]
    bfiles:       reserve u8[rcore.BundleFiles.SIZE]
    font_svc:     reserve u8[font.Service.SIZE]
    open_req:     reserve u8[proto.OpenRequest.SIZE]
    ev_rx_buf:    reserve u8[ipc.CHAN_MAX_MSG_BYTES]
    port_evs:     reserve u8[8 * ipc.PortEvent.SIZE]
    kahlua_vm:    reserve u8[klua.KAHLUA_VM_SIZE]
    kahlua_out:   reserve u8[KAHLUA_OUT_CAP]
    cb_buf:       reserve u8[CALLBACK_BUF_CAP]
    dir_path_buf: reserve u8[256]
    dir_entries:  reserve u8[rcore.MAX_DIR_ENTRIES * devt.DirEntry.SIZE]
    dir_sizes:    reserve u64[rcore.MAX_DIR_ENTRIES]
    file_stat_b:  reserve u8[devt.FileStat.SIZE]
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

    // alloc_rw_vmo(size_bytes) -> (ret0=va, ret1=vmo_h) or (0, 0) on failure
    align 4
    alloc_rw_vmo:
        do
            let sz @ abi.s0, vh @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1
            frame save abi.lr, abi.s0, abi.s1, align 16
                sz := a0
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 := sz
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                vh := r0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := sz
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    a0 := vh
                    a1 = 0
                    a2 = 0
                    invoke free_vmo
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                r1 := vh
            .done:
            end
            ret
        end

    // map_ro_asset_vmo(vmo_handle, magic_le, raw_len_off, is_grd1) -> (ret0=data_ptr, ret1=data_len)
    // Maps 1 probe page first, handles raw magic at +0 OR u64-len prefix with magic at +8,
    // unmaps probe page, then maps full page-aligned RO VmObj. Also writes mapped_va / map_len via stack?
    // Cleanly returns data_ptr (or 0) and data_len (or 0).
    align 4
    map_ro_asset_vmo:
        do
            let vh @ abi.s0, magic @ abi.s1, loff @ abi.s2, is_grd @ abi.s3, pva @ abi.s4, doff @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(tot_b: u64, map_b: u64), align 16
                vh := a0
                magic := a1
                loff := a2
                is_grd := a3

                // Inspect handle to verify it is a valid VmObj
                a0 = sc.SYS_HANDLE_INSPECT
                a1 := vh
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                r0 &= 0xFFFF
                if r0 ~= typ.OBJ_VMOBJ then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // Map first 4 KiB page RO to probe header
                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                movi @a4, typ.PAGE_SIZE
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end
                pva := r0

                if is_grd ~= 0 then
                    a0 := pva
                    invoke rcore.probe_grd1_vmo
                else
                    a0 := pva
                    a1 := magic
                    a2 := loff
                    invoke rcore.probe_asset_vmo
                end
                doff := r0
                mem64[stack + frame.tot_b] = r1

                // Unmap 1-page probe mapping
                a0 = sc.SYS_VM_UNMAP
                movi @a1, proto.HANDLE_SELF_SPACE
                a2 := pva
                movi @a3, typ.PAGE_SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5

                t0 = mem64[stack + frame.tot_b]
                if t0 == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // Page-align total bytes and map entire RO VmObj
                t0 += 4095
                movi @a0, typ.PAGE_MASK
                t0 &= a0
                mem64[stack + frame.map_b] = t0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vh
                a3 = 0
                a4 := t0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                // Return (data_ptr = mapped_va + doff, data_len = tot_b - doff)
                r0 += doff
                r1 = mem64[stack + frame.tot_b]
                r1 -= doff
            .done:
            end
            ret
        end

    // ensure_pool_size(native_w, native_h) -> ret0 = 1 ok, 0 fail
    // Allocates 2-slot backing VmObj, attaches RO handle to Porygon, defers freeing old pool until after present!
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
                    nw = 64
                end
                if nh == 0 then
                    nh = 64
                end

                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.vmo_va]
                if t1 ~= 0 then
                    a0:32 = mem32[t0 + RuntimeState.native_w]
                    a1:32 = mem32[t0 + RuntimeState.native_h]
                    if a0:32 == nw:32 then
                        if a1:32 == nh:32 then
                            r0 = 1
                            goto .done
                        end
                    end
                end

                // 2-slot pool size, each slot 4 KiB-aligned
                sstride := nw
                sstride <<= 2
                sstride *= nh
                sstride += 4095
                movi @t0, typ.PAGE_MASK
                sstride &= t0
                total_b := sstride
                total_b <<= 1

                a0 := total_b
                invoke alloc_rw_vmo
                if r0 == 0 then
                    r0 = 0
                    goto .done
                end
                new_va := r0
                new_vmo := r1

                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.pool_gen]
                t1 += 1
                mem32[t0 + RuntimeState.pool_gen] = t1:32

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

                // Move current pool into deferred-free old_vmo (free any earlier pending old_vmo first)
                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.old_vmo_h]
                a1 = mem64[t0 + RuntimeState.old_vmo_va]
                a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
                if a0 ~= 0 then
                    invoke free_vmo
                    addr @t0, rt
                end
                t1 = mem64[t0 + RuntimeState.vmo_h]
                mem64[t0 + RuntimeState.old_vmo_h] = t1
                t1 = mem64[t0 + RuntimeState.vmo_va]
                mem64[t0 + RuntimeState.old_vmo_va] = t1
                t1 = mem64[t0 + RuntimeState.vmo_bytes]
                mem64[t0 + RuntimeState.old_vmo_bytes] = t1

                mem64[t0 + RuntimeState.vmo_h] = new_vmo
                mem64[t0 + RuntimeState.vmo_va] = new_va
                mem64[t0 + RuntimeState.vmo_bytes] = total_b
                mem64[t0 + RuntimeState.slot_stride] = sstride
                mem32[t0 + RuntimeState.native_w] = nw:32
                mem32[t0 + RuntimeState.native_h] = nh:32
                t1 = 0
                mem32[t0 + RuntimeState.cur_slot] = t1:32
                t1 = 1
                mem32[t0 + RuntimeState.fresh_pool] = t1:32
                r0 = 1
            .done:
            end
            ret
        end

    // os_list_dir(path_ptr, path_len) -> ret0 = entry count written into dir_entries[] & dir_sizes[]
    align 4
    os_list_dir:
        do
            let pptr @ abi.s0, plen @ abi.s1, dir_h @ abi.s2, own_dir @ abi.s3, cnt @ abi.s4, idx @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fh: u64, ent_p: u64), align 16
                pptr := a0
                plen := a1
                own_dir = 0
                cnt = 0

                // Require granted storage_folder Dir handle in Slot 7
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.extra_kind]
                if t1:32 ~= rcore.EXTRA_STORAGE then
                    r0 = 0
                    goto .done
                end

                // Strip leading '/' characters
                while plen >u 0 do
                    t0 = mem8[pptr]
                    if t0 ~= '/' then
                        goto .lead_done
                    end
                    pptr += 1
                    plen -= 1
                end
            .lead_done:
                // Strip trailing '/' characters
                while plen >u 0 do
                    t0 := plen
                    t0 -= 1
                    t1 = mem8[pptr + t0]
                    if t1 ~= '/' then
                        goto .trail_done
                    end
                    plen -= 1
                end
            .trail_done:

                if plen == 0 then
                    movi @dir_h, rcore.HANDLE_EXTRA
                else
                    a0 = sc.SYS_DIR_OPEN
                    movi @a1, rcore.HANDLE_EXTRA
                    a2 := pptr
                    a3 := plen
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_ENUMERATE | typ.RIGHT_INSPECT
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        r0 = 0
                        goto .done
                    end
                    dir_h := r0
                    own_dir = 1
                end

                a0 = sc.SYS_DIR_LIST
                a1 := dir_h
                addr @a2, dir_entries
                movi @a3, rcore.MAX_DIR_ENTRIES * devt.DirEntry.SIZE
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    cnt = 0
                    goto .cleanup
                end
                cnt := r0
                if cnt >u rcore.MAX_DIR_ENTRIES then
                    cnt = rcore.MAX_DIR_ENTRIES
                end

                // Stat each regular file to populate dir_sizes[idx]
                idx = 0
                while idx <u cnt do
                    t0 := idx
                    t0 <<= 3
                    addr @t1, dir_sizes
                    a0 = 0
                    mem64[t1 + t0] = a0

                    t0 := idx
                    t0 <<= 6                    // * 64 (devt.DirEntry.SIZE)
                    addr @t1, dir_entries
                    t0 += t1
                    mem64[stack + frame.ent_p] = t0

                    t1 = mem16[t0 + devt.DirEntry.kind]
                    if t1 ~= devt.GFS_INO_DIR then
                        a0 = sc.SYS_FILE_OPEN
                        a1 := dir_h
                        a2 := t0
                        a2 += devt.DirEntry.name
                        a3 = mem8[t0 + devt.DirEntry.name_len]
                        movi @a4, typ.RIGHT_READ | typ.RIGHT_INSPECT
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            mem64[stack + frame.fh] = r0
                            a0 = sc.SYS_FILE_STAT
                            a1 := r0
                            addr @a2, file_stat_b
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                addr @t0, file_stat_b
                                a0 = mem64[t0 + devt.FileStat.size_bytes]
                                t0 := idx
                                t0 <<= 3
                                addr @t1, dir_sizes
                                mem64[t1 + t0] = a0
                            end
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 = mem64[stack + frame.fh]
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        end
                    end
                    idx += 1
                end

            .cleanup:
                if own_dir ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := dir_h
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 := cnt
            .done:
            end
            ret
        end

    // send_appearance_if_pending() — sends SHELL_SET_APPEARANCE on Slot 7 if granted & pending
    align 4
    send_appearance_if_pending:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.appear_pending]
            if t1:32 == 0 then
                ret
            end
            t1 = 0
            mem32[t0 + rcore.RunnerState.appear_pending] = t1:32

            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.extra_kind]
            if t1:32 ~= rcore.EXTRA_SETTINGS then
                ret
            end

            frame save abi.lr, locals(req: u8[proto.AppearanceRequest.SIZE]), align 16
                addr_stack @t0, frame.req
                t1 = proto.SHELL_SET_APPEARANCE
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.AppearanceRequest.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32

                addr @a0, runner
                t1:32 = mem32[a0 + rcore.RunnerState.appear_theme]
                mem32[t0 + proto.AppearanceRequest.theme] = t1:32
                t1:32 = mem32[a0 + rcore.RunnerState.appear_accent]
                mem32[t0 + proto.AppearanceRequest.accent] = t1:32
                t1:32 = mem32[a0 + rcore.RunnerState.appear_scale]
                mem32[t0 + proto.AppearanceRequest.scale_q16] = t1:32

                movi @a0, rcore.HANDLE_EXTRA
                addr_stack @a1, frame.req
                a2 = proto.AppearanceRequest.SIZE
                a3 = 0
                invoke window.send_raw
            end
            ret
        end

    // host_dispatch(vm_ptr=arg0, nat_id=arg1, nargs=arg2) -> nret=ret0
    // Invoked synchronously by Kahlua VM via rt.rt_host_call for all registered `ui_*` natives.
    align 4
    host_dispatch:
        do
            let vmp @ abi.s0, nid @ abi.s1, nargs @ abi.s2, nret @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                vmp := a0
                nid:32 := a1:32
                nargs:32 := a2:32

                if nid:32 == rcore.NAT_UI_LIST_DIR then
                    a0 := vmp
                    a1 := nargs
                    addr @a2, dir_path_buf
                    a3 = 255
                    invoke rcore.extract_dir_path

                    a1 := r0
                    addr @a0, dir_path_buf
                    invoke os_list_dir

                    a4 := r0
                    a0 := vmp
                    a1 := nargs
                    addr @a2, dir_entries
                    addr @a3, dir_sizes
                    invoke rcore.push_dir_list_result
                    nret := r0
                else
                    addr @a0, runner
                    a1 := vmp
                    a2 := nid
                    a3 := nargs
                    invoke rcore.handle_native
                    nret := r0
                    invoke send_appearance_if_pending
                end

                r0 := nret
            end
            ret
        end

    // register_kahlua_bindings() — registers all 11 plain-English `ui_*` host bindings
    align 4
    register_kahlua_bindings:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            frame save abi.lr, align 16
                addr @a0, kahlua_vm
                addr @a1, host_dispatch
                invoke klua.kahlua_set_host_dispatch

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_text
                a2 = 11
                a3 = rcore.NAT_UI_SET_TEXT
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_value
                a2 = 12
                a3 = rcore.NAT_UI_SET_VALUE
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_checked
                a2 = 14
                a3 = rcore.NAT_UI_SET_CHECKED
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_add_class
                a2 = 12
                a3 = rcore.NAT_UI_ADD_CLASS
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_remove_class
                a2 = 15
                a3 = rcore.NAT_UI_REMOVE_CLASS
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_active
                a2 = 13
                a3 = rcore.NAT_UI_SET_ACTIVE
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_toast
                a2 = 13
                a3 = rcore.NAT_UI_SHOW_TOAST
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_appearance
                a2 = 17
                a3 = rcore.NAT_UI_SET_APPEARANCE
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_sys_info
                a2 = 11
                a3 = rcore.NAT_UI_SYS_INFO
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_list_dir
                a2 = 11
                a3 = rcore.NAT_UI_LIST_DIR
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_close
                a2 = 8
                a3 = rcore.NAT_UI_CLOSE
                invoke klua.kahlua_register_native
            end
            ret
        end

    // dispatch_kahlua_callback() — runs fuel-metered (500,000) Kahlua handler for tree.last_event
    align 4
    dispatch_kahlua_callback:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0
            frame save abi.lr, align 16
                addr @a0, runner
                addr @a1, cb_buf
                movi @a2, CALLBACK_BUF_CAP
                invoke rcore.format_event_callback
                if r0 ~= 0 then
                    a2 := r0
                    addr @a0, kahlua_vm
                    addr @a1, cb_buf
                    movi @a3, rcore.KAHLUA_CALLBACK_FUEL
                    addr @a4, kahlua_out
                    movi @a5, KAHLUA_OUT_CAP
                    invoke klua.kahlua_eval
                end
            end
            ret
        end

    // arm_toast_timer_if_needed() — cancels prior toast timer & arms 3s one-shot Port timer
    align 4
    arm_toast_timer_if_needed:
        do
            let deadline @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.toast_arm_timer]
            if t1:32 == 0 then
                ret
            end
            t1 = 0
            mem32[t0 + rcore.RunnerState.toast_arm_timer] = t1:32

            frame save abi.lr, abi.s0, align 16
                addr @t0, rt
                a2 = mem64[t0 + RuntimeState.toast_timer_id]
                if a2 ~= 0 then
                    t1 = 0
                    mem64[t0 + RuntimeState.toast_timer_id] = t1
                    a0 = sc.SYS_PORT_CANCEL
                    a1 = mem64[t0 + RuntimeState.port_h]
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                invoke usys.u_clock_monotonic
                deadline := r0
                movi @t0, TOAST_TIMEOUT_NS
                deadline += t0

                a0 = sc.SYS_PORT_TIMER
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.port_h]
                a2 := deadline
                a3 = KEY_TOAST_TIMER
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, rt
                    mem64[t0 + RuntimeState.toast_timer_id] = r0
                end
            end
            ret
        end

    // flush_ui_updates() — updates window title, arms toast timer, repaints full OR dirty rects only!
    align 4
    flush_ui_updates:
        do
            let slot_i @ abi.s0, nw @ abi.s1, nh @ abi.s2, dcnt @ abi.s3, idx @ abi.s4, out_n @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(bsurf: u8[blit.BlitSurface.SIZE], pctx: u8[mtypes.PaintContext.SIZE], dmgs: u8[proto.MAX_DAMAGE_RECTS * proto.DamageRect.SIZE], rx0: u64, ry0: u64, rx1: u64, ry1: u64), align 16
                // 1. Update Porygon window title if root <window> text changed
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.title_dirty]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.title_dirty] = t1:32
                    addr @a0, runner
                    invoke rcore.get_window_title
                    if r0 ~= 0 then
                        a1 := r0
                        a2 := r1
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.set_title
                    end
                end

                // 2. Arm toast auto-dismiss timer if requested
                invoke arm_toast_timer_if_needed

                // 3. Check if backing VMO is ready and anything is dirty
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.vmo_va]
                if t1 == 0 then
                    goto .done
                end

                addr @t0, runner
                a0:32 = mem32[t0 + rcore.RunnerState.need_paint]
                a1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_full]
                a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_count]
                a0 |= a1
                a0 |= a2
                if a0:32 == 0 then
                    goto .done
                end

                // 4. Resolve CSS & re-layout if needed
                addr @a0, runner
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                if t1:32 ~= 0 then
                    addr @a1, font_svc
                else
                    a1 = 0
                end
                invoke rcore.prepare_paint

                // 5. Prepare PaintContext
                addr_stack @a0, frame.pctx
                addr_stack @t0, frame.bsurf
                mem64[a0 + mtypes.PaintContext.surface] = t0
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                if t1:32 ~= 0 then
                    addr @t1, font_svc
                else
                    t1 = 0
                end
                mem64[a0 + mtypes.PaintContext.fonts] = t1
                t1 = mem64[t0 + RuntimeState.icons_data_ptr]
                mem64[a0 + mtypes.PaintContext.icons_pack] = t1
                t1 = mem64[t0 + RuntimeState.icons_data_len]
                mem64[a0 + mtypes.PaintContext.icons_len] = t1

                addr @t0, runner
                t1 = mem64[t0 + rcore.RunnerState.vec_scratch_ptr]
                mem64[a0 + mtypes.PaintContext.scratch] = t1
                t1 = mem64[t0 + rcore.RunnerState.vec_scratch_len]
                mem64[a0 + mtypes.PaintContext.scratch_len] = t1
                t1 = mem64[t0 + rcore.RunnerState.icon_gvec_ptr]
                mem64[a0 + mtypes.PaintContext.vector_src] = t1
                t1 = mem64[t0 + rcore.RunnerState.icon_gvec_len]
                mem64[a0 + mtypes.PaintContext.vector_len] = t1

                addr @t0, rt
                nw:32 = mem32[t0 + RuntimeState.native_w]
                nh:32 = mem32[t0 + RuntimeState.native_h]

                // Full repaint vs damage-only repaint
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_full]
                dcnt:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.dirty_count]
                addr @a0, rt
                a1:32 = mem32[a0 + RuntimeState.fresh_pool]
                if t1:32 ~= 0 then
                    goto .do_full
                end
                if a1:32 ~= 0 then
                    goto .do_full
                end
                if dcnt:32 == 0 then
                    goto .clear_and_done
                end

                // ---- Partial Damage-Only Repaint into cur_slot ----
                slot_i:32 = mem32[a0 + RuntimeState.cur_slot]
                a1 = mem64[a0 + RuntimeState.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[a0 + RuntimeState.slot_stride]
                    a1 += t1
                end
                addr_stack @a0, frame.bsurf
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.blit_surface_init

                idx = 0
                out_n = 0
                while idx <u dcnt do
                    if idx >=u proto.MAX_DAMAGE_RECTS then
                        goto .partial_present
                    end
                    // Read dirty_rects[idx] (16B Rect: x, y, w, h)
                    t0 := idx
                    t0 <<= 4
                    addr @t1, runner
                    t1 += rcore.RunnerState.tree + mtypes.Tree.dirty_rects
                    t1 += t0
                    a0:32 = mem32[t1 + mtypes.Rect.x]
                    a1:32 = mem32[t1 + mtypes.Rect.y]
                    a2:32 = mem32[t1 + mtypes.Rect.w]
                    a3:32 = mem32[t1 + mtypes.Rect.h]
                    if_arch x86
                        movsxd @a0, @a0:32
                        movsxd @a1, @a1:32
                        movsxd @a2, @a2:32
                        movsxd @a3, @a3:32
                    elseif_arch aarch64
                        sxtw @a0, @a0:32
                        sxtw @a1, @a1:32
                        sxtw @a2, @a2:32
                        sxtw @a3, @a3:32
                    end
                    a2 += a0                    // x1
                    a3 += a1                    // y1
                    if a0 <s 0 then
                        a0 = 0
                    end
                    if a1 <s 0 then
                        a1 = 0
                    end
                    if a2 >s nw then
                        a2 := nw
                    end
                    if a3 >s nh then
                        a3 := nh
                    end
                    if a2 >s a0 then
                        if a3 >s a1 then
                            mem64[stack + frame.rx0] = a0
                            mem64[stack + frame.ry0] = a1
                            mem64[stack + frame.rx1] = a2
                            mem64[stack + frame.ry1] = a3

                            // Record DamageRect
                            t0 := out_n
                            t0 <<= 4
                            addr_stack @t1, frame.dmgs
                            t1 += t0
                            mem32[t1 + proto.DamageRect.x] = a0:32
                            mem32[t1 + proto.DamageRect.y] = a1:32
                            a4 := a2
                            a4 -= a0
                            mem32[t1 + proto.DamageRect.width] = a4:32
                            a4 := a3
                            a4 -= a1
                            mem32[t1 + proto.DamageRect.height] = a4:32
                            out_n += 1

                            // Clipped repaint of just this dirty rect
                            addr_stack @a0, frame.bsurf
                            a1 = mem64[stack + frame.rx0]
                            a2 = mem64[stack + frame.ry0]
                            a3 = mem64[stack + frame.rx1]
                            a4 = mem64[stack + frame.ry1]
                            invoke blit.blit_set_clip

                            addr @a0, runner
                            a0 += rcore.RunnerState.tree
                            addr_stack @a1, frame.pctx
                            invoke milotic.paint

                            addr @a0, runner
                            addr_stack @a1, frame.pctx
                            invoke rcore.paint_toast_fallback
                        end
                    end
                    idx += 1
                end

            .partial_present:
                if out_n ~= 0 then
                    addr @t0, rt
                    a2:32 = mem32[t0 + RuntimeState.frame_seq]
                    a2 += 1
                    mem32[t0 + RuntimeState.frame_seq] = a2:32
                    a3:32 = mem32[t0 + RuntimeState.config_serial]
                    movi @a0, proto.HANDLE_WINDOW
                    a1 := slot_i
                    addr_stack @a4, frame.dmgs
                    a5 := out_n
                    invoke window.present_damage
                end
                goto .clear_and_done

                // ---- Full Double-Buffered Repaint ----
            .do_full:
                addr @t0, rt
                t1:32 = mem32[t0 + RuntimeState.fresh_pool]
                if t1:32 ~= 0 then
                    slot_i = 0
                    t1 = 0
                    mem32[t0 + RuntimeState.fresh_pool] = t1:32
                    mem32[t0 + RuntimeState.cur_slot] = slot_i:32
                else
                    slot_i:32 = mem32[t0 + RuntimeState.cur_slot]
                    slot_i ^= 1
                    mem32[t0 + RuntimeState.cur_slot] = slot_i:32
                end

                a1 = mem64[t0 + RuntimeState.vmo_va]
                if slot_i ~= 0 then
                    t1 = mem64[t0 + RuntimeState.slot_stride]
                    a1 += t1
                end
                addr_stack @a0, frame.bsurf
                a2 := nw
                a3 := nh
                a4 := nw
                invoke blit.blit_surface_init

                addr @a0, runner
                a0 += rcore.RunnerState.tree
                addr_stack @a1, frame.pctx
                invoke milotic.paint

                addr @a0, runner
                addr_stack @a1, frame.pctx
                invoke rcore.paint_toast_fallback

                // Present full surface (damage_count = 0)
                addr @t0, rt
                a2:32 = mem32[t0 + RuntimeState.frame_seq]
                a2 += 1
                mem32[t0 + RuntimeState.frame_seq] = a2:32
                a3:32 = mem32[t0 + RuntimeState.config_serial]
                movi @a0, proto.HANDLE_WINDOW
                a1 := slot_i
                a4 = 0
                a5 = 0
                invoke window.present_damage

                // Safely release any deferred prior VMO pool ONLY AFTER presenting the new pool!
                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.old_vmo_h]
                if a0 ~= 0 then
                    a1 = mem64[t0 + RuntimeState.old_vmo_va]
                    a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
                    t1 = 0
                    mem64[t0 + RuntimeState.old_vmo_h] = t1
                    mem64[t0 + RuntimeState.old_vmo_va] = t1
                    mem64[t0 + RuntimeState.old_vmo_bytes] = t1
                    invoke free_vmo
                end

            .clear_and_done:
                addr @a0, runner
                a0 += rcore.RunnerState.tree
                invoke mtypes.clear_dirty
                addr @t0, runner
                t1 = 0
                mem32[t0 + rcore.RunnerState.need_paint] = t1:32
            .done:
            end
            ret
        end

    // handle_porygon_event(buf_ptr, blen)
    align 4
    handle_porygon_event:
        do
            let bufp @ abi.s0, blen @ abi.s1, kind @ abi.s2, lx @ abi.s3, ly @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a1 <u proto.Header.SIZE then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                bufp := a0
                blen := a1
                kind = mem16[bufp + proto.Header.kind]

                if kind == proto.EVENT_CONFIGURED then
                    if blen <u proto.ConfigureEvent.SIZE then
                        goto .done
                    end
                    addr @t0, rt
                    t1:32 = mem32[bufp + proto.Header.serial]
                    mem32[t0 + RuntimeState.config_serial] = t1:32

                    movi @a0, proto.HANDLE_WINDOW
                    a1 := t1
                    invoke window.ack_configure

                    a0:32 = mem32[bufp + proto.ConfigureEvent.native_width]
                    a1:32 = mem32[bufp + proto.ConfigureEvent.native_height]
                    invoke ensure_pool_size
                    if r0 ~= 0 then
                        addr @a0, runner
                        a1 := bufp
                        addr @t0, rt
                        t1:32 = mem32[t0 + RuntimeState.fonts_ready]
                        if t1:32 ~= 0 then
                            addr @a2, font_svc
                        else
                            a2 = 0
                        end
                        invoke rcore.apply_configure
                        invoke flush_ui_updates
                    end

                elseif kind == proto.EVENT_FOCUS then
                    addr @a0, runner
                    a1:32 = mem32[bufp + proto.Header.aux]
                    invoke rcore.apply_focus
                    invoke flush_ui_updates

                elseif kind == proto.EVENT_POINTER then
                    if blen <u proto.PointerEvent.SIZE then
                        goto .done
                    end
                    // Convert Q24.8 surface-local coordinates to integer logical points
                    lx:32 = mem32[bufp + proto.PointerEvent.x_q8]
                    ly:32 = mem32[bufp + proto.PointerEvent.y_q8]
                    if_arch x86
                        movsxd @lx, @lx:32
                        movsxd @ly, @ly:32
                    elseif_arch aarch64
                        sxtw @lx, @lx:32
                        sxtw @ly, @ly:32
                    end
                    lx >>>= 8
                    ly >>>= 8

                    t0:32 = mem32[bufp + proto.PointerEvent.kind]
                    if t0:32 == proto.POINTER_MOVE then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        invoke milotic.on_pointer_move
                        if r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    elseif t0:32 == proto.POINTER_ENTER then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        invoke milotic.on_pointer_move
                    elseif t0:32 == proto.POINTER_LEAVE then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 = -1
                        a2 = -1
                        invoke milotic.on_pointer_move
                    elseif t0:32 == proto.POINTER_SCROLL then
                        addr @a0, runner
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.scroll_y]
                        if_arch x86
                            movsxd @a3, @a3:32
                        elseif_arch aarch64
                            sxtw @a3, @a3:32
                        end
                        invoke rcore.on_scroll
                    elseif t0:32 == proto.POINTER_DOWN then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.button]
                        a4 = 1
                        invoke milotic.on_pointer_button
                        if r0 == mtypes.EVENT_BEGIN_MOVE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                            invoke window.begin_move
                        elseif r0 == mtypes.EVENT_BEGIN_RESIZE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1:32 = mem32[bufp + proto.PointerEvent.press_serial]
                            addr @t0, runner
                            a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.last_event + mtypes.UiEvent.aux]
                            invoke window.begin_resize
                        elseif r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    elseif t0:32 == proto.POINTER_UP then
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.button]
                        a4 = 0
                        invoke milotic.on_pointer_button
                        if r0 == mtypes.EVENT_CLOSE_REQUESTED then
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.close
                            addr @t0, runner
                            t1 = 1
                            mem32[t0 + rcore.RunnerState.should_exit] = t1:32
                        elseif r0 == mtypes.EVENT_TOGGLE_MAXIMIZE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1 = proto.REQUEST_TOGGLE_MAX
                            invoke window.request_state
                        elseif r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    end
                    invoke flush_ui_updates

                elseif kind == proto.EVENT_KEY then
                    if blen <u proto.KeyEvent.SIZE then
                        goto .done
                    end
                    t0:32 = mem32[bufp + proto.KeyEvent.key_flags]
                    movi @t1, devt.KEY_DOWN | devt.KEY_REPEAT
                    t0 &= t1
                    if t0 == 0 then
                        goto .done
                    end
                    addr @a0, runner
                    a0 += rcore.RunnerState.tree
                    a1:32 = mem32[bufp + proto.KeyEvent.hid_code]
                    a2:32 = mem32[bufp + proto.KeyEvent.utf32]
                    a3:32 = mem32[bufp + proto.KeyEvent.modifiers]
                    a4 = 1
                    invoke milotic.on_key
                    if r0 ~= mtypes.EVENT_NONE then
                        invoke dispatch_kahlua_callback
                    end
                    invoke flush_ui_updates

                elseif kind == proto.EVENT_CLOSE_REQUESTED then
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.close
                    addr @t0, runner
                    t1 = 1
                    mem32[t0 + rcore.RunnerState.should_exit] = t1:32
                end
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
            let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, key @ abi.s3, ev_closed @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Inspect optional Slot 7 (HANDLE_EXTRA): system_settings ChannelEnd OR storage_folder Dir
            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, rcore.HANDLE_EXTRA
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            t1 = rcore.EXTRA_NONE
            if r1 == err.OK then
                r0 &= 0xFFFF
                if r0 == typ.OBJ_CHANNEL_END then
                    t1 = rcore.EXTRA_SETTINGS
                elseif r0 == typ.OBJ_DIR then
                    t1 = rcore.EXTRA_STORAGE
                end
            end
            addr @t0, rt
            mem32[t0 + RuntimeState.extra_kind] = t1:32

            // 2. Allocate private 2.5 MiB RW VmObj for Milotic arenas
            movi @a0, rcore.ARENA_TOTAL_BYTES
            invoke alloc_rw_vmo
            if r0 == 0 then
                goto .exit_fail
            end
            addr @t0, rt
            mem64[t0 + RuntimeState.arena_va] = r0
            mem64[t0 + RuntimeState.arena_vmo_h] = r1

            // 3. Initialize RunnerState with SysPage VA and Extra capability kind
            addr @a0, runner
            a1 := r0
            movi @a2, typ.SYSPAGE_VA
            a3:32 = mem32[t0 + RuntimeState.extra_kind]
            invoke rcore.init

            // 4. Map Slot 4 (HANDLE_FONTS: fonts.gfnt) and initialize FontService
            movi @a0, proto.HANDLE_FONTS
            movi @a1, rcore.MAGIC_GFNT
            a2 = 8
            a3 = 0
            invoke map_ro_asset_vmo
            if r0 ~= 0 then
                addr @t0, rt
                mem64[t0 + RuntimeState.fonts_va] = r0
                mem64[t0 + RuntimeState.fonts_map_len] = r1
                addr @a0, font_svc
                a1 := r0
                a2 := r1
                addr @t1, runner
                a3 = mem64[t1 + rcore.RunnerState.font_cache_ptr]
                movi @a4, rcore.FONT_CACHE_CAP
                invoke font.init
                if r0 == 0 then
                    addr @t0, rt
                    t1 = 1
                    mem32[t0 + RuntimeState.fonts_ready] = t1:32
                end
            end

            // 5. Map Slot 5 (HANDLE_ICONS: icons.gvp / core_icons.gvp)
            movi @a0, proto.HANDLE_ICONS
            movi @a1, rcore.MAGIC_GVP2
            a2 = 24
            a3 = 0
            invoke map_ro_asset_vmo
            if r0 ~= 0 then
                addr @t0, rt
                mem64[t0 + RuntimeState.icons_data_ptr] = r0
                mem64[t0 + RuntimeState.icons_data_len] = r1
            end

            // 6. Map Slot 6 (HANDLE_BUNDLE: .app GRD1 bundle) and resolve app.toml / view.uiml / style.css / main.lua
            movi @a0, proto.HANDLE_BUNDLE
            movi @a1, rcore.MAGIC_GRD1
            a2 = 16
            a3 = 1
            invoke map_ro_asset_vmo
            if r0 == 0 then
                goto .exit_fail
            end
            addr @t0, rt
            mem64[t0 + RuntimeState.bundle_data_ptr] = r0
            mem64[t0 + RuntimeState.bundle_data_len] = r1

            a0 := r0
            a1 := r1
            addr @a2, bfiles
            invoke rcore.load_bundle_files
            if r0 == 0 then
                goto .exit_fail
            end

            // 7. Parse view.uiml + embedded system.css + optional style.css
            addr @a0, runner
            addr @a1, bfiles
            addr @a2, sys_css_start
            addr @a3, sys_css_end
            a3 -= a2
            invoke rcore.load_document
            if r0 ~= mtypes.OK then
                goto .exit_fail
            end

            // 8. Allocate private 1 MiB Kahlua heap VmObj & initialize isolated Kahlua 5.5 VM
            movi @a0, rcore.KAHLUA_HEAP_BYTES
            invoke alloc_rw_vmo
            if r0 == 0 then
                goto .exit_fail
            end
            addr @t0, rt
            mem64[t0 + RuntimeState.kheap_va] = r0
            mem64[t0 + RuntimeState.kheap_vmo_h] = r1

            a1 := r0
            addr @a0, kahlua_vm
            movi @a2, rcore.KAHLUA_HEAP_BYTES
            invoke klua.kahlua_init
            if r0 ~= 0 then
                goto .exit_fail
            end

            invoke register_kahlua_bindings

            // 9. Evaluate bundle's main.lua (initializes handlers & live initial state)
            addr @t0, bfiles
            a1 = mem64[t0 + rcore.BundleFiles.script_ptr]
            a2 = mem64[t0 + rcore.BundleFiles.script_len]
            if a1 ~= 0 then
                if a2 ~= 0 then
                    addr @a0, kahlua_vm
                    movi @a3, rcore.KAHLUA_INIT_FUEL
                    addr @a4, kahlua_out
                    movi @a5, KAHLUA_OUT_CAP
                    invoke klua.kahlua_eval
                end
            end

            // 10. Create single Port (cap 16) and bind Slot 3 (HANDLE_WINDOW)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, proto.HANDLE_SELF_JOB
            a2 = 16
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .exit_fail
            end
            addr @t0, rt
            mem64[t0 + RuntimeState.port_h] = r0

            a1 := r0
            a0 = sc.SYS_PORT_BIND
            movi @a2, proto.HANDLE_WINDOW
            a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
            a4 = KEY_WINDOW
            a5 = 0
            invoke usys.u_syscall5

            // 11. Build OpenRequest from <window> + app.toml and open CSD window
            addr @a0, runner
            addr @a1, bfiles
            addr @a2, open_req
            invoke rcore.build_open_request

            movi @a0, proto.HANDLE_WINDOW
            addr @a1, open_req
            invoke window.open

            // 12. Single-Port Event Loop (0% Idle CPU)
        .wait_loop:
            addr @t0, runner
            t1:32 = mem32[t0 + rcore.RunnerState.should_exit]
            if t1:32 ~= 0 then
                goto .exit_ok
            end

            a0 = sc.SYS_PORT_WAIT
            addr @t0, rt
            a1 = mem64[t0 + RuntimeState.port_h]
            addr @a2, port_evs
            a3 = 8
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .wait_loop
            end

            drained := r0
            i = 0
            while i <u drained do
                ev_ptr := i
                ev_ptr <<= 6                    // * 64 (ipc.PortEvent.SIZE)
                addr @t0, port_evs
                ev_ptr += t0
                key = mem64[ev_ptr + ipc.PortEvent.user_key]

                ev_closed = 0
                t0 = mem64[ev_ptr + ipc.PortEvent.result0]
                t0 &= ipc.SIG_PEER_CLOSED
                if t0 ~= 0 then
                    ev_closed = 1
                end
                t0 = mem16[ev_ptr + ipc.PortEvent.flags]
                t0 &= ipc.EV_F_PEER_CLOSED
                if t0 ~= 0 then
                    ev_closed = 1
                end

                if key == KEY_WINDOW then
                .drain_win:
                    movi @a0, proto.HANDLE_WINDOW
                    addr @a1, ev_rx_buf
                    movi @a2, ipc.CHAN_MAX_MSG_BYTES
                    a3 = 0
                    invoke window.receive_event
                    t0 = err.ERR_AGAIN
                    if r1 == t0 then
                        goto .win_drained
                    end
                    if r1 ~= err.OK then
                        goto .exit_ok
                    end
                    a1 := r0
                    addr @a0, ev_rx_buf
                    invoke handle_porygon_event
                    addr @t0, runner
                    t1:32 = mem32[t0 + rcore.RunnerState.should_exit]
                    if t1:32 ~= 0 then
                        goto .exit_ok
                    end
                    goto .drain_win
                .win_drained:
                    if ev_closed ~= 0 then
                        goto .exit_ok
                    end
                elseif key == KEY_TOAST_TIMER then
                    addr @t0, rt
                    t1 = 0
                    mem64[t0 + RuntimeState.toast_timer_id] = t1
                    addr @a0, runner
                    invoke rcore.dismiss_toast
                    invoke flush_ui_updates
                end
                i += 1
            end
            goto .wait_loop

        .exit_ok:
            // Cleanly close window & release backing VMOs
            movi @a0, proto.HANDLE_WINDOW
            invoke window.close

            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.vmo_h]
            a1 = mem64[t0 + RuntimeState.vmo_va]
            a2 = mem64[t0 + RuntimeState.vmo_bytes]
            invoke free_vmo

            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.old_vmo_h]
            a1 = mem64[t0 + RuntimeState.old_vmo_va]
            a2 = mem64[t0 + RuntimeState.old_vmo_bytes]
            invoke free_vmo

            a0 = sc.SYS_PROC_EXIT
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5

        .exit_fail:
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
        .spin:
            a0 = sc.SYS_THREAD_YIELD
            a1 = 0
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            goto .spin
        end

    // ---- Shared Library Code Emits (Zero Duplication) ----
    emit usys.text
    emit toml.text
    emit deflate.text
    emit codec.text
    emit png.text
    emit blit.text
    emit math.text
    emit color.text
    emit surf.text
    emit effects.text
    emit font.text
    emit vec.text
    emit window.text
    emit mtypes.text
    emit muiml.text
    emit mcss.text
    emit mlay.text
    emit mren.text
    emit milotic.text
    emit rcore.text
    emit klua.text
end
