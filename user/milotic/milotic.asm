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
KEY_SETTINGS     = 3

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
    fs_port_h:       u64        // +0xE0  dedicated Port for synchronous GFS CoW tx commits
    last_cursor:     u32        // +0xE8  last sent proto.CURSOR_* (avoid redundant IPC)
    _pad1:           u32        // +0xEC
    settings_h:      u64        // +0xF0  optional system_settings ChannelEnd (Slot 7)
    storage_h:       u64        // +0xF8  optional storage_folder Dir (Slot 7 or Slot 8)
    media_vmo_h:     u64        // +0x100 on-demand decoded media RW VmObj
    media_va:        u64        // +0x108 mapped VA of media_vmo_h
end
assert RuntimeState.SIZE == 0x110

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
    str_ui_sys_info:        byte "ui_sys_info"
    str_ui_list_dir:        byte "ui_list_dir"
    str_ui_close:           byte "ui_close"
    str_ui_clear:           byte "ui_clear"
    str_ui_add:             byte "ui_add"
    str_ui_set_icon:        byte "ui_set_icon"
    str_ui_set_disabled:    byte "ui_set_disabled"
    str_ui_set_tooltip:     byte "ui_set_tooltip"
    str_ui_show_menu:       byte "ui_show_menu"
    str_ui_show_dialog:     byte "ui_show_dialog"
    str_ui_clipboard_copy:  byte "ui_clipboard_copy"
    str_ui_clipboard_paste: byte "ui_clipboard_paste"
    str_ui_launch_app:      byte "ui_launch_app"
    str_ui_notify:          byte "ui_notify"
    str_ui_set_prefs:       byte "ui_set_prefs"
    str_fs_mkdir:           byte "fs_mkdir"
    str_fs_rename:          byte "fs_rename"
    str_fs_delete:          byte "fs_delete"
    str_fs_copy:            byte "fs_copy"
    str_fs_volume_info:       byte "fs_volume_info"
    str_ui_show_file_chooser: byte "ui_show_file_chooser"
    str_ui_focus:             byte "ui_focus"
    str_ui_scroll_to:         byte "ui_scroll_to"
    str_ui_load_media:        byte "ui_load_media"
    str_ui_text_insert:       byte "ui_text_insert"
    str_ui_text_wrap:         byte "ui_text_wrap"
    str_ui_text_backspace:    byte "ui_text_backspace"
    str_ui_set_window_size:   byte "ui_set_window_size"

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
    emit milotic.rodata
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
    dir_path_buf:  reserve u8[256]
    dir_path_buf2: reserve u8[256]
    dir_entries:   reserve u8[rcore.MAX_DIR_ENTRIES * devt.DirEntry.SIZE]
    dir_sizes:     reserve u64[rcore.MAX_DIR_ENTRIES]
    file_stat_b:   reserve u8[devt.FileStat.SIZE]
    fs_tx_op:      reserve u8[devt.FsTxOp.SIZE]
    fs_port_ev:    reserve u8[ipc.PortEvent.SIZE]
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

                // Require granted storage_folder Dir handle (Slot 7 or Slot 8)
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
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
                    addr @t0, rt
                    dir_h = mem64[t0 + RuntimeState.storage_h]
                else
                    a0 = sc.SYS_DIR_OPEN
                    addr @t0, rt
                    a1 = mem64[t0 + RuntimeState.storage_h]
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
                            a1 := r0
                            a0 = sc.SYS_FILE_STAT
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

    // ---- Scoped GFS CoW Transaction Helpers (Slot 7 == OBJ_DIR ONLY) ----

    // fs_ensure_port() -> ret0 = fs_port_h (or 0 on failure)
    align 4
    fs_ensure_port:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            addr @t0, rt
            r0 = mem64[t0 + RuntimeState.fs_port_h]
            if r0 ~= 0 then
                ret
            end
            frame save abi.lr, align 16
                a0 = sc.SYS_PORT_CREATE
                movi @a1, proto.HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                else
                    addr @t0, rt
                    mem64[t0 + RuntimeState.fs_port_h] = r0
                end
            end
            ret
        end

    // fs_strip_slashes(ptr, len) -> (ret0=new_ptr, ret1=new_len)
    align 4
    fs_strip_slashes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            r0 := a0
            r1 := a1
            while r1 >u 0 do
                t0 = mem8[r0]
                if t0 ~= '/' then
                    goto .lead_ok
                end
                r0 += 1
                r1 -= 1
            end
        .lead_ok:
            while r1 >u 0 do
                t0 := r1
                t0 -= 1
                t1 = mem8[r0 + t0]
                if t1 ~= '/' then
                    goto .trail_ok
                end
                r1 -= 1
            end
        .trail_ok:
            ret
        end

    // fs_split_parent_leaf(ptr, len) -> (ret0=parent_len, ret1=leaf_off); (0, 0) if no '/'
    align 4
    fs_split_parent_leaf:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            t0 := a1
            while t0 >u 0 do
                t0 -= 1
                t1 = mem8[a0 + t0]
                if t1 == '/' then
                    r0 := t0
                    r1 := t0
                    r1 += 1
                    ret
                end
            end
            r0 = 0
            r1 = 0
            ret
        end

    // fs_zero_txop() — zeroes fs_tx_op buffer
    align 4
    fs_zero_txop:
        do
            let t0 @ abi.t0, t1 @ abi.t1, a0 @ abi.arg0
            addr @t0, fs_tx_op
            t1 = 0
            a0 = 0
            while a0 <u devt.FsTxOp.SIZE do
                mem64[t0 + a0] = t1
                a0 += 8
            end
            ret
        end

    // fs_tx_commit_wait(dir_h, tx_id) -> ret0 = 1 if committed OK, 0 otherwise
    align 4
    fs_tx_commit_wait:
        do
            let dir_h @ abi.s0, tx_id @ abi.s1, fport @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                dir_h := a0
                tx_id := a1
                invoke fs_ensure_port
                if r0 == 0 then
                    goto .abort
                end
                fport := r0

                a0 = sc.SYS_FS_TX_COMMIT
                a1 := dir_h
                a2 := tx_id
                a3 := fport
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .abort
                end

                a0 = sc.SYS_PORT_WAIT
                a1 := fport
                addr @a2, fs_port_ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                addr @t0, fs_port_ev
                r0:32 = mem32[t0 + ipc.PortEvent.status]
                if r0:32 == err.OK then
                    r0 = 1
                else
                    r0 = 0
                end
                goto .done

            .abort:
                a0 = sc.SYS_FS_TX_ABORT
                a1 := dir_h
                a2 := tx_id
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 = 0
            .done:
            end
            ret
        end

    // os_fs_mkdir(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    align 4
    os_fs_mkdir:
        do
            let pptr @ abi.s0, plen @ abi.s1, dir_h @ abi.s2, own_dir @ abi.s3, tx_id @ abi.s4, ok @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(leaf_p: u64, leaf_l: u64), align 16
                own_dir = 0
                tx_id = 0
                ok = 0

                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                invoke fs_strip_slashes
                pptr := r0
                plen := r1
                if plen == 0 then
                    goto .done
                end

                a0 := pptr
                a1 := plen
                invoke fs_split_parent_leaf
                if r0 ~= 0 then
                    a3 := r0
                    t0 := r1
                    t1 := pptr
                    t1 += t0
                    mem64[stack + frame.leaf_p] = t1
                    t1 := plen
                    t1 -= t0
                    mem64[stack + frame.leaf_l] = t1

                    a0 = sc.SYS_DIR_OPEN
                    addr @t0, rt
                    a1 = mem64[t0 + RuntimeState.storage_h]
                    a2 := pptr
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_FLUSH
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .done
                    end
                    dir_h := r0
                    own_dir = 1
                else
                    mem64[stack + frame.leaf_p] = pptr
                    mem64[stack + frame.leaf_l] = plen
                    addr @t0, rt
                    dir_h = mem64[t0 + RuntimeState.storage_h]
                end

                a0 = sc.SYS_FS_TX_BEGIN
                a1 := dir_h
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                tx_id := r0

                invoke fs_zero_txop
                addr @t0, fs_tx_op
                t1 = devt.FS_TX_OP_CREATE_DIR
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                t1 = mem64[stack + frame.leaf_p]
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = mem64[stack + frame.leaf_l]
                mem32[t0 + devt.FsTxOp.path_len] = t1:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 := dir_h
                a2 := tx_id
                addr @a3, fs_tx_op
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_FS_TX_ABORT
                    a1 := dir_h
                    a2 := tx_id
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .cleanup
                end

                a0 := dir_h
                a1 := tx_id
                invoke fs_tx_commit_wait
                ok := r0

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
            .done:
                r0 := ok
            end
            ret
        end

    // os_fs_delete(path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    align 4
    os_fs_delete:
        do
            let pptr @ abi.s0, plen @ abi.s1, tx_id @ abi.s2, ok @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                ok = 0
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                invoke fs_strip_slashes
                pptr := r0
                plen := r1
                if plen == 0 then
                    goto .done
                end

                a0 = sc.SYS_FS_TX_BEGIN
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.storage_h]
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                tx_id := r0

                invoke fs_zero_txop
                addr @t0, fs_tx_op
                t1 = devt.FS_TX_OP_UNLINK
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                mem64[t0 + devt.FsTxOp.path_ptr] = pptr
                mem32[t0 + devt.FsTxOp.path_len] = plen:32

                a0 = sc.SYS_FS_TX_STAGE
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.storage_h]
                a2 := tx_id
                addr @a3, fs_tx_op
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_FS_TX_ABORT
                    addr @t0, rt
                    a1 = mem64[t0 + RuntimeState.storage_h]
                    a2 := tx_id
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .done
                end

                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := tx_id
                invoke fs_tx_commit_wait
                ok := r0
            .done:
                r0 := ok
            end
            ret
        end

    // os_fs_rename(old_ptr, old_len, new_ptr, new_len) -> ret0 = 1 ok, 0 fail
    align 4
    os_fs_rename:
        do
            let op @ abi.s0, ol @ abi.s1, np @ abi.s2, nl @ abi.s3, tx_id @ abi.s4, ok @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                ok = 0
                np := a2
                nl := a3
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                invoke fs_strip_slashes
                op := r0
                ol := r1
                a0 := np
                a1 := nl
                invoke fs_strip_slashes
                np := r0
                nl := r1
                if ol == 0 then
                    goto .done
                end
                if nl == 0 then
                    goto .done
                end

                // GFS FS_TX_OP_RENAME takes a single leaf name for dst_path
                a0 := np
                a1 := nl
                invoke fs_split_parent_leaf
                if r0 ~= 0 then
                    np += r1
                    nl -= r1
                end
                if nl == 0 then
                    goto .done
                end

                a0 = sc.SYS_FS_TX_BEGIN
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.storage_h]
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                tx_id := r0

                invoke fs_zero_txop
                addr @t0, fs_tx_op
                t1 = devt.FS_TX_OP_RENAME
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                mem64[t0 + devt.FsTxOp.path_ptr] = op
                mem32[t0 + devt.FsTxOp.path_len] = ol:32
                mem64[t0 + devt.FsTxOp.dst_ptr] = np
                mem32[t0 + devt.FsTxOp.dst_len] = nl:32

                a0 = sc.SYS_FS_TX_STAGE
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.storage_h]
                a2 := tx_id
                addr @a3, fs_tx_op
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    a0 = sc.SYS_FS_TX_ABORT
                    addr @t0, rt
                    a1 = mem64[t0 + RuntimeState.storage_h]
                    a2 := tx_id
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    goto .done
                end

                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.storage_h]
                a1 := tx_id
                invoke fs_tx_commit_wait
                ok := r0
            .done:
                r0 := ok
            end
            ret
        end

    // os_fs_copy(src_ptr, src_len, dst_ptr, dst_len) -> ret0 = 1 ok, 0 fail
    // Reads source file via SYS_FILE_AS_VMO and writes destination atomically in 4 KiB CoW chunks.
    align 4
    os_fs_copy:
        do
            let src_p @ abi.s0, src_l @ abi.s1, dst_p @ abi.s2, dst_l @ abi.s3, fh @ abi.s4, vmo_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fsize: u64, map_va: u64, map_len: u64, dir_h: u64, own_dir: u64, leaf_p: u64, leaf_l: u64, tx_id: u64, off: u64, ch: u64, ok: u64), align 16
                fh = 0
                vmo_h = 0
                t0 = 0
                mem64[stack + frame.fsize] = t0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0
                mem64[stack + frame.dir_h] = t0
                mem64[stack + frame.own_dir] = t0
                mem64[stack + frame.tx_id] = t0
                mem64[stack + frame.ok] = t0
                dst_p := a2
                dst_l := a3

                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                invoke fs_strip_slashes
                src_p := r0
                src_l := r1
                a0 := dst_p
                a1 := dst_l
                invoke fs_strip_slashes
                dst_p := r0
                dst_l := r1
                if src_l == 0 then
                    goto .done
                end
                if dst_l == 0 then
                    goto .done
                end

                // 1. Open and stat source file
                a0 = sc.SYS_FILE_OPEN
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.storage_h]
                a2 := src_p
                a3 := src_l
                movi @a4, typ.RIGHT_READ | typ.RIGHT_INSPECT | typ.RIGHT_MAP
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                fh := r0

                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, file_stat_b
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr @t0, file_stat_b
                t1 = mem64[t0 + devt.FileStat.size_bytes]
                mem64[stack + frame.fsize] = t1
                movi @a0, devt.GFS_FILE_VMO_MAX_PAGES * typ.PAGE_SIZE
                if t1 >u a0 then
                    goto .cleanup
                end

                // Map RO VMO of source file when non-empty
                if t1 >u 0 then
                    a0 = sc.SYS_FILE_AS_VMO
                    a1 := fh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .cleanup
                    end
                    vmo_h := r0

                    t0 = mem64[stack + frame.fsize]
                    t0 += 4095
                    movi @t1, typ.PAGE_MASK
                    t0 &= t1
                    mem64[stack + frame.map_len] = t0

                    movi @a0, proto.HANDLE_SELF_SPACE
                    a1 = 0
                    a2 := vmo_h
                    a3 = 0
                    a4 := t0
                    a5 = mm.VM_PROT_READ
                    invoke usys.u_sys_vm_map
                    if r1 ~= err.OK then
                        goto .cleanup
                    end
                    mem64[stack + frame.map_va] = r0
                end

                // 2. Resolve destination parent dir + leaf
                a0 := dst_p
                a1 := dst_l
                invoke fs_split_parent_leaf
                if r0 ~= 0 then
                    a3 := r0
                    t0 := r1
                    t1 := dst_p
                    t1 += t0
                    mem64[stack + frame.leaf_p] = t1
                    t1 := dst_l
                    t1 -= t0
                    mem64[stack + frame.leaf_l] = t1

                    a0 = sc.SYS_DIR_OPEN
                    addr @t0, rt
                    a1 = mem64[t0 + RuntimeState.storage_h]
                    a2 := dst_p
                    movi @a4, typ.RIGHT_READ | typ.RIGHT_WRITE | typ.RIGHT_FLUSH
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        goto .cleanup
                    end
                    mem64[stack + frame.dir_h] = r0
                    t0 = 1
                    mem64[stack + frame.own_dir] = t0
                else
                    mem64[stack + frame.leaf_p] = dst_p
                    mem64[stack + frame.leaf_l] = dst_l
                    addr @t0, rt
                    t0 = mem64[t0 + RuntimeState.storage_h]
                    mem64[stack + frame.dir_h] = t0
                end

                // 3. Atomic CoW create + chunked write + commit
                a0 = sc.SYS_FS_TX_BEGIN
                a1 = mem64[stack + frame.dir_h]
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.tx_id] = r0

                invoke fs_zero_txop
                addr @t0, fs_tx_op
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                t1 = mem64[stack + frame.leaf_p]
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = mem64[stack + frame.leaf_l]
                mem32[t0 + devt.FsTxOp.path_len] = t1:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 = mem64[stack + frame.dir_h]
                a2 = mem64[stack + frame.tx_id]
                addr @a3, fs_tx_op
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_EXISTS
                    if r1 ~= t0 then
                        goto .abort_tx
                    end
                end

                t0 = 0
                mem64[stack + frame.off] = t0
            .wr_loop:
                t0 = mem64[stack + frame.off]
                t1 = mem64[stack + frame.fsize]
                t1 -= t0
                movi @a0, 4096
                if t1 >u a0 then
                    t1 := a0
                end
                mem64[stack + frame.ch] = t1

                invoke fs_zero_txop
                addr @t0, fs_tx_op
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode] = t1:32
                t1 = mem64[stack + frame.leaf_p]
                mem64[t0 + devt.FsTxOp.path_ptr] = t1
                t1 = mem64[stack + frame.leaf_l]
                mem32[t0 + devt.FsTxOp.path_len] = t1:32
                t1 = mem64[stack + frame.off]
                a0 = mem64[stack + frame.map_va]
                a0 += t1
                mem64[t0 + devt.FsTxOp.data_ptr] = a0
                a1 = mem64[stack + frame.ch]
                mem32[t0 + devt.FsTxOp.data_len] = a1:32
                mem32[t0 + devt.FsTxOp.file_off] = t1:32

                a0 = sc.SYS_FS_TX_STAGE
                a1 = mem64[stack + frame.dir_h]
                a2 = mem64[stack + frame.tx_id]
                addr @a3, fs_tx_op
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .abort_tx
                end

                t0 = mem64[stack + frame.off]
                t1 = mem64[stack + frame.ch]
                t0 += t1
                mem64[stack + frame.off] = t0
                t1 = mem64[stack + frame.fsize]
                if t0 <u t1 then
                    goto .wr_loop
                end

                a0 = mem64[stack + frame.dir_h]
                a1 = mem64[stack + frame.tx_id]
                t0 = 0
                mem64[stack + frame.tx_id] = t0
                invoke fs_tx_commit_wait
                mem64[stack + frame.ok] = r0
                goto .cleanup

            .abort_tx:
                a2 = mem64[stack + frame.tx_id]
                if a2 ~= 0 then
                    a0 = sc.SYS_FS_TX_ABORT
                    a1 = mem64[stack + frame.dir_h]
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .cleanup:
                a0 := vmo_h
                a1 = mem64[stack + frame.map_va]
                a2 = mem64[stack + frame.map_len]
                invoke free_vmo
                if fh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                t0 = mem64[stack + frame.own_dir]
                if t0 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 = mem64[stack + frame.dir_h]
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .done:
                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // os_load_media(node_id: i32, path_ptr, path_len) -> ret0 = 1 ok, 0 fail
    // Reads a .png, .gvec, or .app (GRD1) file from rt.storage_h and decodes into on-demand media VMO.
    align 4
    os_load_media:
        do
            let nid @ abi.s0, p_ptr @ abi.s1, p_len @ abi.s2, fh @ abi.s3, vmo_h @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(fsize: u64, map_va: u64, map_len: u64, ok: u64, mspec: u8[rcore.MediaDecodeSpec.SIZE]), align 16
                nid := a0
                p_ptr := a1
                p_len := a2
                fh = 0
                vmo_h = 0
                t0 = 0
                mem64[stack + frame.fsize] = t0
                mem64[stack + frame.map_va] = t0
                mem64[stack + frame.map_len] = t0
                mem64[stack + frame.ok] = t0

                if nid <s 0 then
                    goto .done
                end
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.storage_h]
                if t1 == 0 then
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_strip_slashes
                p_ptr := r0
                p_len := r1
                if p_len == 0 then
                    goto .done
                end

                // 1. Open and stat file on GFS
                a0 = sc.SYS_FILE_OPEN
                addr @t0, rt
                a1 = mem64[t0 + RuntimeState.storage_h]
                a2 := p_ptr
                a3 := p_len
                movi @a4, typ.RIGHT_READ | typ.RIGHT_INSPECT | typ.RIGHT_MAP
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                fh := r0

                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, file_stat_b
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                addr @t0, file_stat_b
                t1 = mem64[t0 + devt.FileStat.size_bytes]
                if t1 == 0 then
                    goto .cleanup
                end
                movi @a0, devt.GFS_FILE_VMO_MAX_PAGES * typ.PAGE_SIZE
                if t1 >u a0 then
                    goto .cleanup
                end
                mem64[stack + frame.fsize] = t1

                // 2. Map RO VMO of source file
                a0 = sc.SYS_FILE_AS_VMO
                a1 := fh
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .cleanup
                end
                vmo_h := r0

                t0 = mem64[stack + frame.fsize]
                t0 += 4095
                movi @t1, typ.PAGE_MASK
                t0 &= t1
                mem64[stack + frame.map_len] = t0

                movi @a0, proto.HANDLE_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a4 := t0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .cleanup
                end
                mem64[stack + frame.map_va] = r0

                // 3. Allocate on-demand media RW VMO if not yet created
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.media_va]
                if t1 == 0 then
                    movi @a0, rcore.MEDIA_VMO_BYTES
                    invoke alloc_rw_vmo
                    if r0 == 0 then
                        goto .cleanup
                    end
                    addr @t0, rt
                    mem64[t0 + RuntimeState.media_va] = r0
                    mem64[t0 + RuntimeState.media_vmo_h] = r1
                    t1 := r0
                end

                // 4. Decode PNG / GVEC / GRD1 icon.gvec via runner_core
                addr_stack @a1, frame.mspec
                mem32[a1 + rcore.MediaDecodeSpec.node_id] = nid:32
                t0 = 0
                mem32[a1 + rcore.MediaDecodeSpec._pad0] = t0:32
                t0 = mem64[stack + frame.map_va]
                mem64[a1 + rcore.MediaDecodeSpec.src_ptr] = t0
                t0 = mem64[stack + frame.fsize]
                mem64[a1 + rcore.MediaDecodeSpec.src_len] = t0
                mem64[a1 + rcore.MediaDecodeSpec.dst_ptr] = t1
                movi @t0, rcore.MEDIA_PIXELS_CAP
                mem64[a1 + rcore.MediaDecodeSpec.dst_cap] = t0
                t1 += t0
                mem64[a1 + rcore.MediaDecodeSpec.scratch_ptr] = t1
                movi @t0, rcore.MEDIA_SCRATCH_CAP
                mem64[a1 + rcore.MediaDecodeSpec.scratch_cap] = t0

                addr @a0, runner
                invoke rcore.decode_loaded_media
                mem64[stack + frame.ok] = r0

            .cleanup:
                a0 := vmo_h
                a1 = mem64[stack + frame.map_va]
                a2 = mem64[stack + frame.map_len]
                invoke free_vmo
                if fh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
            .done:
                r0 = mem64[stack + frame.ok]
            end
            ret
        end

    // sync_cursor_if_changed() — sends MSG_SET_CURSOR only when tree.active_cursor changes
    align 4
    sync_cursor_if_changed:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            addr @t0, runner
            a1 = mem8[t0 + rcore.RunnerState.tree + mtypes.Tree.active_cursor]
            addr @t0, rt
            t1:32 = mem32[t0 + RuntimeState.last_cursor]
            if a1:32 == t1:32 then
                ret
            end
            mem32[t0 + RuntimeState.last_cursor] = a1:32
            frame save abi.lr, align 16
                movi @a0, proto.HANDLE_WINDOW
                invoke window.set_cursor
            end
            ret
        end

    // flush_pending_ipc() — sends pending appearance, clipboard, app launch, notify, and prefs messages
    align 4
    flush_pending_ipc:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, locals(areq: u8[proto.AppearanceRequest.SIZE], lreq: u8[proto.LaunchRequest.SIZE], nreq: u8[proto.NotifyMessage.SIZE], preq: u8[proto.PrefsRequest.SIZE]), align 16
                // 1. Clipboard copy (MSG_CLIPBOARD_SET on HANDLE_WINDOW)
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.clip_copy_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.clip_copy_pending] = t1:32
                    movi @a0, proto.HANDLE_WINDOW
                    addr @a1, runner
                    a2:32 = mem32[a1 + rcore.RunnerState.clip_out_len]
                    movi @t1, rcore.RunnerState.clip_out_buf
                    a1 += t1
                    invoke window.clipboard_set
                end

                // 2. Clipboard get (MSG_CLIPBOARD_GET on HANDLE_WINDOW)
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.clip_get_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.clip_get_pending] = t1:32
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.clipboard_get
                end

                // 2b. Programmatic window resize (MSG_SET_SIZE on HANDLE_WINDOW)
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.win_resize_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.win_resize_pending] = t1:32
                    a1:32 = mem32[t0 + rcore.RunnerState.win_resize_w]
                    a2:32 = mem32[t0 + rcore.RunnerState.win_resize_h]
                    movi @a0, proto.HANDLE_WINDOW
                    invoke window.set_size
                end

                // Remaining shell-control messages require granted system_settings ChannelEnd
                addr @t0, rt
                t1 = mem64[t0 + RuntimeState.settings_h]
                if t1 == 0 then
                    addr @t0, runner
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.appear_pending] = t1:32
                    mem32[t0 + rcore.RunnerState.launch_pending] = t1:32
                    mem32[t0 + rcore.RunnerState.notify_pending] = t1:32
                    mem32[t0 + rcore.RunnerState.prefs_pending] = t1:32
                    goto .done
                end

                // 3. SHELL_SET_APPEARANCE
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.appear_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.appear_pending] = t1:32
                    addr_stack @t0, frame.areq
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
                    addr @t0, rt
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    addr_stack @a1, frame.areq
                    a2 = proto.AppearanceRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                // 4. SHELL_LAUNCH_APP
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.launch_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.launch_pending] = t1:32
                    addr_stack @t0, frame.lreq
                    a0 = 0
                    while a0 <u proto.LaunchRequest.SIZE do
                        mem64[t0 + a0] = t1
                        a0 += 8
                    end
                    t1 = proto.SHELL_LAUNCH_APP
                    mem16[t0 + proto.Header.kind] = t1
                    t1 = proto.LaunchRequest.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    addr @a0, runner
                    a2:32 = mem32[a0 + rcore.RunnerState.launch_len]
                    if a2 >u 63 then
                        a2 = 63
                    end
                    mem32[t0 + proto.LaunchRequest.path_len] = a2:32
                    movi @t1, rcore.RunnerState.launch_buf
                    a0 += t1
                    a1 := t0
                    a1 += proto.LaunchRequest.path
                    a3 = 0
                    while a3 <u a2 do
                        t1 = mem8[a0 + a3]
                        mem8[a1 + a3] = t1
                        a3 += 1
                    end
                    addr @t0, rt
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    addr_stack @a1, frame.lreq
                    a2 = proto.LaunchRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                // 5. SHELL_NOTIFY
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.notify_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.notify_pending] = t1:32
                    addr_stack @t0, frame.nreq
                    a0 = 0
                    while a0 <u proto.NotifyMessage.SIZE do
                        mem32[t0 + a0] = t1:32
                        a0 += 4
                    end
                    t1 = proto.SHELL_NOTIFY
                    mem16[t0 + proto.Header.kind] = t1
                    t1 = proto.NotifyMessage.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    t1 = 1
                    mem32[t0 + proto.NotifyMessage.urgency] = t1:32

                    addr @a0, runner
                    a2:32 = mem32[a0 + rcore.RunnerState.notify_title_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem16[t0 + proto.NotifyMessage.title_len] = a2
                    a1 := t0
                    a1 += proto.NotifyMessage.title
                    movi @t1, rcore.RunnerState.notify_title
                    a0 += t1
                    a3 = 0
                    while a3 <u a2 do
                        t1 = mem8[a0 + a3]
                        mem8[a1 + a3] = t1
                        a3 += 1
                    end

                    addr @a0, runner
                    a2:32 = mem32[a0 + rcore.RunnerState.notify_body_len]
                    if a2 >u 95 then
                        a2 = 95
                    end
                    mem16[t0 + proto.NotifyMessage.body_len] = a2
                    a1 := t0
                    a1 += proto.NotifyMessage.body
                    movi @t1, rcore.RunnerState.notify_body
                    a0 += t1
                    a3 = 0
                    while a3 <u a2 do
                        t1 = mem8[a0 + a3]
                        mem8[a1 + a3] = t1
                        a3 += 1
                    end

                    addr @a0, runner
                    a2:32 = mem32[a0 + rcore.RunnerState.notify_icon_len]
                    if a2 >u 47 then
                        a2 = 47
                    end
                    mem16[t0 + proto.NotifyMessage.icon_len] = a2
                    a1 := t0
                    a1 += proto.NotifyMessage.icon
                    movi @t1, rcore.RunnerState.notify_icon
                    a0 += t1
                    a3 = 0
                    while a3 <u a2 do
                        t1 = mem8[a0 + a3]
                        mem8[a1 + a3] = t1
                        a3 += 1
                    end

                    addr @t0, rt
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    addr_stack @a1, frame.nreq
                    a2 = proto.NotifyMessage.SIZE
                    a3 = 0
                    invoke window.send_raw
                end

                // 6. SHELL_SET_PREFS
                addr @t0, runner
                t1:32 = mem32[t0 + rcore.RunnerState.prefs_pending]
                if t1:32 ~= 0 then
                    t1 = 0
                    mem32[t0 + rcore.RunnerState.prefs_pending] = t1:32
                    addr_stack @t0, frame.preq
                    t1 = proto.SHELL_SET_PREFS
                    mem16[t0 + proto.Header.kind] = t1
                    t1 = 0
                    mem16[t0 + proto.Header.flags] = t1
                    t1 = proto.PrefsRequest.SIZE
                    mem32[t0 + proto.Header.size] = t1:32
                    t1 = 0
                    mem32[t0 + proto.Header.serial] = t1:32
                    mem32[t0 + proto.Header.aux] = t1:32

                    addr @a0, runner
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_night_light]
                    mem32[t0 + proto.PrefsRequest.night_light] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_hot_corners]
                    mem32[t0 + proto.PrefsRequest.hot_corners] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_dock_intellihide]
                    mem32[t0 + proto.PrefsRequest.dock_intellihide] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_onboarding_done]
                    mem32[t0 + proto.PrefsRequest.onboarding_done] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_clock_24h]
                    mem32[t0 + proto.PrefsRequest.clock_24h] = t1:32
                    t1:32 = mem32[a0 + rcore.RunnerState.prefs_dnd]
                    mem32[t0 + proto.PrefsRequest.dnd_enabled] = t1:32

                    addr @t0, rt
                    a0 = mem64[t0 + RuntimeState.settings_h]
                    addr_stack @a1, frame.preq
                    a2 = proto.PrefsRequest.SIZE
                    a3 = 0
                    invoke window.send_raw
                end
            .done:
            end
            ret
        end

    // reload_chooser_dir() — lists runner.tree.chooser.dir_path via Slot 7 GFS (if granted) and populates entries
    align 4
    reload_chooser_dir:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, runner
                movi @t1, rcore.RunnerState.tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_len
                t0 += t1
                a1 = mem16[t0]
                addr @a0, runner
                movi @t1, rcore.RunnerState.tree + mtypes.Tree.chooser + mtypes.OverlayFileChooser.dir_path
                a0 += t1
                invoke os_list_dir

                a2 := r0
                addr @a0, runner
                addr @a1, dir_entries
                invoke rcore.populate_chooser_from_dir
            end
            ret
        end

    // host_dispatch(vm_ptr=arg0, nat_id=arg1, nargs=arg2) -> nret=ret0
    // Invoked synchronously by Kahlua VM via rt.rt_host_call for all registered `ui_*` & `fs_*` natives.
    align 4
    host_dispatch:
        do
            let vmp @ abi.s0, nid @ abi.s1, nargs @ abi.s2, nret @ abi.s3, p1_l @ abi.s4, p2_l @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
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

                elseif nid:32 == rcore.NAT_FS_MKDIR then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    a4 = 255
                    invoke rcore.extract_str_arg
                    a1 := r0
                    addr @a0, dir_path_buf
                    invoke os_fs_mkdir
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_DELETE then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    a4 = 255
                    invoke rcore.extract_str_arg
                    a1 := r0
                    addr @a0, dir_path_buf
                    invoke os_fs_delete
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_RENAME then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    a4 = 255
                    invoke rcore.extract_str_arg
                    p1_l := r0
                    a0 := vmp
                    a1 := nargs
                    a2 = 1
                    addr @a3, dir_path_buf2
                    a4 = 255
                    invoke rcore.extract_str_arg
                    p2_l := r0
                    addr @a0, dir_path_buf
                    a1 := p1_l
                    addr @a2, dir_path_buf2
                    a3 := p2_l
                    invoke os_fs_rename
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_COPY then
                    a0 := vmp
                    a1 := nargs
                    a2 = 0
                    addr @a3, dir_path_buf
                    a4 = 255
                    invoke rcore.extract_str_arg
                    p1_l := r0
                    a0 := vmp
                    a1 := nargs
                    a2 = 1
                    addr @a3, dir_path_buf2
                    a4 = 255
                    invoke rcore.extract_str_arg
                    p2_l := r0
                    addr @a0, dir_path_buf
                    a1 := p1_l
                    addr @a2, dir_path_buf2
                    a3 := p2_l
                    invoke os_fs_copy
                    a2 := r0
                    a0 := vmp
                    a1 := nargs
                    invoke rcore.push_bool_result
                    nret := r0

                elseif nid:32 == rcore.NAT_FS_VOLUME_INFO then
                    // List root dir and summarize files, dirs, and total bytes
                    addr @a0, dir_path_buf
                    a1 = 0
                    invoke os_list_dir
                    p1_l := r0                  // count
                    a2 = 0                      // files
                    a3 = 0                      // dirs
                    a4 = 0                      // used_bytes
                    p2_l = 0                    // idx
                    while p2_l <u p1_l do
                        t0 := p2_l
                        t0 <<= 6
                        addr @t1, dir_entries
                        t0 += t1
                        t1 = mem16[t0 + devt.DirEntry.kind]
                        if t1 == devt.GFS_INO_DIR then
                            a3 += 1
                        else
                            a2 += 1
                            t0 := p2_l
                            t0 <<= 3
                            addr @t1, dir_sizes
                            t0 = mem64[t1 + t0]
                            a4 += t0
                        end
                        p2_l += 1
                    end
                    a0 := vmp
                    a1 := nargs
                    movi @a5, devt.GFS_BLOCK_SIZE
                    invoke rcore.push_volume_info_result
                    nret := r0

                elseif nid:32 == rcore.NAT_UI_SHOW_FILE_CHOOSER then
                    addr @a0, runner
                    a1 := vmp
                    a2 := nargs
                    invoke rcore.open_file_chooser_from_lua
                    if r0 ~= 0 then
                        invoke reload_chooser_dir
                    end
                    nret = 0

                elseif nid:32 == rcore.NAT_UI_LOAD_MEDIA then
                    addr @a0, runner
                    a1 := vmp
                    a2 := nargs
                    addr @a3, dir_path_buf
                    a4 = 255
                    invoke rcore.extract_media_args
                    p1_l := r0
                    p2_l := r1
                    a0 := p1_l
                    addr @a1, dir_path_buf
                    a2 := p2_l
                    invoke os_load_media
                    a3 := r0
                    addr @a0, runner
                    a1 := vmp
                    a2 := nargs
                    invoke rcore.push_media_result
                    nret := r0

                else
                    addr @a0, runner
                    a1 := vmp
                    a2 := nid
                    a3 := nargs
                    invoke rcore.handle_native
                    nret := r0
                    invoke flush_pending_ipc
                end

                r0 := nret
            end
            ret
        end

    // register_kahlua_bindings() — registers all 28 plain-English `ui_*` & `fs_*` host bindings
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

                addr @a0, kahlua_vm
                addr @a1, str_ui_clear
                a2 = 8
                a3 = rcore.NAT_UI_CLEAR
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_add
                a2 = 6
                a3 = rcore.NAT_UI_ADD
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_icon
                a2 = 11
                a3 = rcore.NAT_UI_SET_ICON
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_disabled
                a2 = 15
                a3 = rcore.NAT_UI_SET_DISABLED
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_tooltip
                a2 = 14
                a3 = rcore.NAT_UI_SET_TOOLTIP
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_menu
                a2 = 12
                a3 = rcore.NAT_UI_SHOW_MENU
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_dialog
                a2 = 14
                a3 = rcore.NAT_UI_SHOW_DIALOG
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_clipboard_copy
                a2 = 17
                a3 = rcore.NAT_UI_CLIPBOARD_COPY
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_clipboard_paste
                a2 = 18
                a3 = rcore.NAT_UI_CLIPBOARD_PASTE
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_launch_app
                a2 = 13
                a3 = rcore.NAT_UI_LAUNCH_APP
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_notify
                a2 = 9
                a3 = rcore.NAT_UI_NOTIFY
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_prefs
                a2 = 12
                a3 = rcore.NAT_UI_SET_PREFS
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_mkdir
                a2 = 8
                a3 = rcore.NAT_FS_MKDIR
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_rename
                a2 = 9
                a3 = rcore.NAT_FS_RENAME
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_delete
                a2 = 9
                a3 = rcore.NAT_FS_DELETE
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_copy
                a2 = 7
                a3 = rcore.NAT_FS_COPY
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_fs_volume_info
                a2 = 14
                a3 = rcore.NAT_FS_VOLUME_INFO
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_show_file_chooser
                a2 = 20
                a3 = rcore.NAT_UI_SHOW_FILE_CHOOSER
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_focus
                a2 = 8
                a3 = rcore.NAT_UI_FOCUS
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_scroll_to
                a2 = 12
                a3 = rcore.NAT_UI_SCROLL_TO
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_load_media
                a2 = 13
                a3 = rcore.NAT_UI_LOAD_MEDIA
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_text_insert
                a2 = 14
                a3 = rcore.NAT_UI_TEXT_INSERT
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_text_wrap
                a2 = 12
                a3 = rcore.NAT_UI_TEXT_WRAP
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_text_backspace
                a2 = 17
                a3 = rcore.NAT_UI_TEXT_BACKSPACE
                invoke klua.kahlua_register_native

                addr @a0, kahlua_vm
                addr @a1, str_ui_set_window_size
                a2 = 18
                a3 = rcore.NAT_UI_SET_WINDOW_SIZE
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
                        a2 := r1
                        a1 := r0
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
                t1 = mem64[t0 + rcore.RunnerState.media_ptr]
                mem64[a0 + mtypes.PaintContext.media_data] = t1
                t1 = mem64[t0 + rcore.RunnerState.media_len]
                mem64[a0 + mtypes.PaintContext.media_len] = t1
                t1:32 = mem32[t0 + rcore.RunnerState.media_kind]
                mem32[a0 + mtypes.PaintContext.media_kind] = t1:32
                t1:32 = mem32[t0 + rcore.RunnerState.media_w]
                mem32[a0 + mtypes.PaintContext.media_w] = t1:32
                t1:32 = mem32[t0 + rcore.RunnerState.media_h]
                mem32[a0 + mtypes.PaintContext.media_h] = t1:32
                t1:32 = mem32[t0 + rcore.RunnerState.media_node_id]
                mem32[a0 + mtypes.PaintContext.media_node] = t1:32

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
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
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
                        if r0 ~= 0 then
                            addr @t0, rt
                            t1 = mem64[t0 + RuntimeState.kheap_va]
                            if t1 ~= 0 then
                                addr @a0, runner
                                addr @a1, cb_buf
                                movi @a2, CALLBACK_BUF_CAP
                                invoke rcore.format_appearance_callback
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
                        end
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
                        invoke usys.u_clock_monotonic
                        a0 := r0
                        movi @a1, 1000000
                        invoke math.divide_signed_64
                        a5 := r0
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.button]
                        a4 = 1
                        invoke milotic.on_pointer_button_at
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
                        elseif r0 == mtypes.EVENT_TOGGLE_MAXIMIZE then
                            movi @a0, proto.HANDLE_WINDOW
                            a1 = proto.REQUEST_TOGGLE_MAX
                            invoke window.request_state
                        elseif r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    elseif t0:32 == proto.POINTER_UP then
                        invoke usys.u_clock_monotonic
                        a0 := r0
                        movi @a1, 1000000
                        invoke math.divide_signed_64
                        a5 := r0
                        addr @a0, runner
                        a0 += rcore.RunnerState.tree
                        a1 := lx
                        a2 := ly
                        a3:32 = mem32[bufp + proto.PointerEvent.button]
                        a4 = 0
                        invoke milotic.on_pointer_button_at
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
                        elseif r0 == mtypes.EVENT_MINIMIZE_REQ then
                            movi @a0, proto.HANDLE_WINDOW
                            a1 = proto.REQUEST_MINIMIZE
                            invoke window.request_state
                        elseif r0 == mtypes.EVENT_CLIPBOARD_COPY then
                            addr @t0, runner
                            a1 = mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.strings]
                            t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.off]
                            a1 += t1
                            a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.len]
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.clipboard_set
                        elseif r0 == mtypes.EVENT_CLIPBOARD_PASTE then
                            movi @a0, proto.HANDLE_WINDOW
                            invoke window.clipboard_get
                        elseif r0 == mtypes.EVENT_CHOOSER_NAV then
                            invoke reload_chooser_dir
                        elseif r0 ~= mtypes.EVENT_NONE then
                            invoke dispatch_kahlua_callback
                        end
                    end
                    invoke sync_cursor_if_changed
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
                    if r0 == mtypes.EVENT_CLIPBOARD_COPY then
                        addr @t0, runner
                        a1 = mem64[t0 + rcore.RunnerState.tree + mtypes.Tree.strings]
                        t1:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.off]
                        a1 += t1
                        a2:32 = mem32[t0 + rcore.RunnerState.tree + mtypes.Tree.clip_span + mtypes.Span.len]
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.clipboard_set
                    elseif r0 == mtypes.EVENT_CLIPBOARD_PASTE then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.clipboard_get
                    elseif r0 == mtypes.EVENT_CLOSE_REQUESTED then
                        movi @a0, proto.HANDLE_WINDOW
                        invoke window.close
                        addr @t0, runner
                        t1 = 1
                        mem32[t0 + rcore.RunnerState.should_exit] = t1:32
                    elseif r0 == mtypes.EVENT_TOGGLE_MAXIMIZE then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.REQUEST_TOGGLE_MAX
                        invoke window.request_state
                    elseif r0 == mtypes.EVENT_MINIMIZE_REQ then
                        movi @a0, proto.HANDLE_WINDOW
                        a1 = proto.REQUEST_MINIMIZE
                        invoke window.request_state
                    elseif r0 == mtypes.EVENT_CHOOSER_NAV then
                        invoke reload_chooser_dir
                    elseif r0 ~= mtypes.EVENT_NONE then
                        invoke dispatch_kahlua_callback
                    end
                    invoke sync_cursor_if_changed
                    invoke flush_ui_updates

                elseif kind == proto.EVENT_CLIPBOARD_DATA then
                    lx := bufp
                    lx += proto.Header.SIZE
                    ly := blen
                    ly -= proto.Header.SIZE
                    t0:32 = mem32[bufp + proto.Header.aux]
                    if t0 <u ly then
                        ly := t0
                    end
                    addr @a0, runner
                    a1 := lx
                    a2 := ly
                    invoke rcore.store_clipboard_data

                    addr @a0, runner
                    a0 += rcore.RunnerState.tree
                    a1 := lx
                    a2 := ly
                    invoke milotic.paste_text
                    if r0 ~= mtypes.EVENT_NONE then
                        invoke dispatch_kahlua_callback
                    end

                    addr @a0, runner
                    addr @a1, cb_buf
                    movi @a2, CALLBACK_BUF_CAP
                    invoke rcore.format_clipboard_callback
                    if r0 ~= 0 then
                        a2 := r0
                        addr @a0, kahlua_vm
                        addr @a1, cb_buf
                        movi @a3, rcore.KAHLUA_CALLBACK_FUEL
                        addr @a4, kahlua_out
                        movi @a5, KAHLUA_OUT_CAP
                        invoke klua.kahlua_eval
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

    // drain_settings_channel() — drains queued SHELL_SET_PREFS messages from Slot 7 settings_h,
    // updates runner.live_*, and notifies Lua via on_prefs_changed() + flush_ui_updates.
    align 4
    drain_settings_channel:
        do
            let any_changed @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, rt
            t1 = mem64[t0 + RuntimeState.settings_h]
            if t1 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, align 16
                any_changed = 0
            .drain:
                addr @t0, rt
                a0 = mem64[t0 + RuntimeState.settings_h]
                if a0 == 0 then
                    goto .drained
                end
                addr @a1, ev_rx_buf
                movi @a2, ipc.CHAN_MAX_MSG_BYTES
                a3 = 0
                invoke window.receive_event
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .drained
                end
                if r1 ~= err.OK then
                    // Peer closed or error: close and clear settings_h so port won't spin
                    addr @t0, rt
                    a1 = mem64[t0 + RuntimeState.settings_h]
                    t1 = 0
                    mem64[t0 + RuntimeState.settings_h] = t1
                    if a1 ~= 0 then
                        a0 = sc.SYS_HANDLE_CLOSE
                        a2 = 0
                        a3 = 0
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                    end
                    goto .drained
                end
                a2 := r0
                addr @a0, runner
                addr @a1, ev_rx_buf
                invoke rcore.apply_live_prefs
                if r0 ~= 0 then
                    any_changed = 1
                end
                goto .drain

            .drained:
                if any_changed ~= 0 then
                    addr @t0, rt
                    t1 = mem64[t0 + RuntimeState.kheap_va]
                    if t1 ~= 0 then
                        addr @a0, runner
                        addr @a1, cb_buf
                        movi @a2, CALLBACK_BUF_CAP
                        invoke rcore.format_prefs_callback
                        if r0 ~= 0 then
                            a2 := r0
                            addr @a0, kahlua_vm
                            addr @a1, cb_buf
                            movi @a3, rcore.KAHLUA_CALLBACK_FUEL
                            addr @a4, kahlua_out
                            movi @a5, KAHLUA_OUT_CAP
                            invoke klua.kahlua_eval
                        end
                        invoke flush_ui_updates
                    end
                end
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

            // 1. Inspect optional Slot 7 (HANDLE_EXTRA) & Slot 8 (HANDLE_EXTRA + 1):
            //    supports system_settings (ChannelEnd) AND storage_folder (Dir) simultaneously!
            addr @t0, rt
            t1 = 0
            mem32[t0 + RuntimeState.extra_kind] = t1:32
            mem64[t0 + RuntimeState.settings_h] = t1
            mem64[t0 + RuntimeState.storage_h] = t1

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, rcore.HANDLE_EXTRA
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                addr @t0, rt
                if r0 == typ.OBJ_CHANNEL_END then
                    movi @t1, rcore.HANDLE_EXTRA
                    mem64[t0 + RuntimeState.settings_h] = t1
                    t1:32 = mem32[t0 + RuntimeState.extra_kind]
                    t1 |= rcore.EXTRA_SETTINGS
                    mem32[t0 + RuntimeState.extra_kind] = t1:32
                elseif r0 == typ.OBJ_DIR then
                    movi @t1, rcore.HANDLE_EXTRA
                    mem64[t0 + RuntimeState.storage_h] = t1
                    t1:32 = mem32[t0 + RuntimeState.extra_kind]
                    t1 |= rcore.EXTRA_STORAGE
                    mem32[t0 + RuntimeState.extra_kind] = t1:32
                end
            end

            a0 = sc.SYS_HANDLE_INSPECT
            movi @a1, rcore.HANDLE_EXTRA + 1
            a2 = 0
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 == err.OK then
                r0 &= 0xFFFF
                addr @t0, rt
                if r0 == typ.OBJ_CHANNEL_END then
                    movi @t1, rcore.HANDLE_EXTRA + 1
                    mem64[t0 + RuntimeState.settings_h] = t1
                    t1:32 = mem32[t0 + RuntimeState.extra_kind]
                    t1 |= rcore.EXTRA_SETTINGS
                    mem32[t0 + RuntimeState.extra_kind] = t1:32
                elseif r0 == typ.OBJ_DIR then
                    movi @t1, rcore.HANDLE_EXTRA + 1
                    mem64[t0 + RuntimeState.storage_h] = t1
                    t1:32 = mem32[t0 + RuntimeState.extra_kind]
                    t1 |= rcore.EXTRA_STORAGE
                    mem32[t0 + RuntimeState.extra_kind] = t1:32
                end
            end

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
            a1 := r0
            addr @a0, runner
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
                a2 := r1
                a1 := r0
                addr @a0, font_svc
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

            // Bind optional Slot 7 system_settings channel (KEY_SETTINGS) and drain any initial SHELL_SET_PREFS
            addr @t0, rt
            a2 = mem64[t0 + RuntimeState.settings_h]
            if a2 ~= 0 then
                a1 = mem64[t0 + RuntimeState.port_h]
                a0 = sc.SYS_PORT_BIND
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_SETTINGS
                a5 = 0
                invoke usys.u_syscall5
                invoke drain_settings_channel
            end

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
                elseif key == KEY_SETTINGS then
                    invoke drain_settings_channel
                    if ev_closed ~= 0 then
                        addr @t0, rt
                        a1 = mem64[t0 + RuntimeState.settings_h]
                        if a1 ~= 0 then
                            t1 = 0
                            mem64[t0 + RuntimeState.settings_h] = t1
                            a0 = sc.SYS_HANDLE_CLOSE
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        end
                    end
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

            addr @t0, rt
            a0 = mem64[t0 + RuntimeState.media_vmo_h]
            a1 = mem64[t0 + RuntimeState.media_va]
            movi @a2, rcore.MEDIA_VMO_BYTES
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
