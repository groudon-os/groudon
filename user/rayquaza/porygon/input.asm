// user/rayquaza/porygon/input.asm — Porygon Hardware Input Drain, Hit-Testing, Focus, Grabs, Tiling & Hotkeys
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.

import "l0/types.asm" as typ
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/rayquaza/protocol.asm" as proto
import "user/rayquaza/porygon/state.asm" as pstate

if_arch x86
    bits 64
end

// ============================================================================
// Constants
// ============================================================================

HID_KEY_S              = 0x16
HID_KEY_ESC            = 0x29
HID_KEY_RIGHT          = 0x4F
HID_KEY_LEFT           = 0x50

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract hid_to_utf32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract hit_test_logical
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract set_focus
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 352
    stack_net 0
end

contract send_pointer_event
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end

contract send_scroll_event
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end

contract apply_window_state
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

contract switch_workspace
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

contract toggle_overview
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

contract dismiss_popovers
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract handle_grab_motion
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 416
    stack_net 0
end

contract handle_overview_click
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 480
    stack_net 0
end

if_arch x86
    contract drain_hardware_input
        inputs    none
        outputs   none
        clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
        stack_max 704
        stack_net 0
    end
elseif_arch aarch64
    contract drain_hardware_input
        inputs    none
        outputs   none
        clobbers  x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, flags
        stack_max 704
        stack_net 0
    end
end

// ============================================================================
// Read-Only Keymaps & Log Strings + BSS Event Scratch
// ============================================================================

region rodata, align=8
    // USB HID 0x1E..0x38 unshifted & shifted ASCII tables (27 entries)
    hid_sym_norm:
        byte '1', '2', '3', '4', '5', '6', '7', '8', '9', '0'
        byte 10,  27,  8,   9,   ' ', '-', '=', '[', ']', '\\'
        byte '#', ';', 39,  '`', ',', '.', '/'
    hid_sym_shift:
        byte '!', '@', '#', '$', '%', '^', '&', '*', '(', ')'
        byte 10,  27,  8,   9,   ' ', '_', '+', '{', '}', '|'
        byte '~', ':', '"', '~', '<', '>', '?'

    str_moved_pfx:   byte "[porygon] moved ", 0
    str_moved_to:    byte " to ", 0
    str_resized_pfx: byte "[porygon] resized ", 0
    str_comma:       byte ",", 0
    str_x:           byte "x", 0
    str_nl:          byte "\n", 0
end

region bss, nobits, align=16
    hw_ev_buf:  reserve u8[16 * devt.InputEvent.SIZE]
    hw_ovf_buf: reserve u8[devt.InputOverflowSnapshot.SIZE]
end

// ============================================================================
// Executable Implementation
// ============================================================================

region text, align=16

    // hid_to_utf32(hid_usage: u32, mods: u32) -> utf32: u32 (0 if non-printable)
    align 4
    hid_to_utf32:
        do
            let hid @ abi.arg0, mods @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            hid &= 0xFFFF
            if hid >=u 0x04 then
                if hid <=u 0x1D then
                    // Letter a..z
                    t0 := mods
                    t0 &= devt.MOD_SHIFT
                    t1 := mods
                    t1 &= devt.MOD_CAPS
                    // Shift XOR CapsLock
                    if t0 ~= 0 then
                        t0 = 1
                    end
                    if t1 ~= 0 then
                        t1 = 1
                    end
                    t0 ^= t1
                    r0 := hid
                    r0 -= 0x04
                    if t0 ~= 0 then
                        r0 += 'A'
                    else
                        r0 += 'a'
                    end
                    ret
                end
            end
            if hid >=u 0x1E then
                if hid <=u 0x38 then
                    t1 := hid
                    t1 -= 0x1E
                    t0 := mods
                    t0 &= devt.MOD_SHIFT
                    if t0 ~= 0 then
                        addr @t0, hid_sym_shift
                    else
                        addr @t0, hid_sym_norm
                    end
                    r0 = mem8[t0 + t1]
                    ret
                end
            end
            r0 = 0
            ret
        end

    // hit_test_logical(lx: i32, ly: i32) -> ret0 = slot_idx or SLOT_NONE (-1)
    // Strictly top-down: overlay panels -> popovers -> top/bottom panels -> dialogs -> windows on active workspace
    align 4
    hit_test_logical:
        do
            let lx @ abi.s0, ly @ abi.s1, pass @ abi.s2, best_slot @ abi.s3, best_z @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                if_arch x86
                    movsxd @lx, @a0:32
                    movsxd @ly, @a1:32
                elseif_arch aarch64
                    sxtw @lx, @a0:32
                    sxtw @ly, @a1:32
                end

                pass = 0
                while pass <u 5 do
                    best_slot = pstate.SLOT_NONE
                    best_z = 0
                    a2 = 0
                    while a2 <u pstate.MAX_SURFACES do
                        a0 := a2
                        invoke pstate.slot_ptr
                        a3 := r0
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.in_use]
                        if t0:32 <u 2 then
                            goto .next_s
                        end

                        a4:32 = mem32[a3 + pstate.SurfaceSlot.role]
                        a5 = 0
                        if pass == 0 then
                            if a4:32 == proto.ROLE_PANEL then
                                t0:32 = mem32[a3 + pstate.SurfaceSlot.panel_visible]
                                if t0:32 ~= 0 then
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.anchor]
                                    if t0:32 == proto.ANCHOR_OVERLAY then
                                        a5 = 1
                                    end
                                end
                            end
                        elseif pass == 1 then
                            if a4:32 == proto.ROLE_POPOVER then
                                a5 = 1
                            end
                        elseif pass == 2 then
                            if a4:32 == proto.ROLE_PANEL then
                                t0:32 = mem32[a3 + pstate.SurfaceSlot.panel_visible]
                                if t0:32 ~= 0 then
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.anchor]
                                    if t0:32 == proto.ANCHOR_TOP then
                                        a5 = 1
                                    elseif t0:32 == proto.ANCHOR_BOTTOM then
                                        a5 = 1
                                    end
                                end
                            end
                        elseif pass == 3 then
                            if a4:32 == proto.ROLE_DIALOG then
                                addr @t1, pstate.comp
                                t0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                t1:32 = mem32[a3 + pstate.SurfaceSlot.workspace]
                                if t0:32 == t1:32 then
                                    a5 = 1
                                end
                            end
                        else
                            if a4:32 == proto.ROLE_WINDOW then
                                addr @t1, pstate.comp
                                t0:32 = mem32[t1 + pstate.CompositorState.active_workspace]
                                t1:32 = mem32[a3 + pstate.SurfaceSlot.workspace]
                                if t0:32 == t1:32 then
                                    t0:32 = mem32[a3 + pstate.SurfaceSlot.states]
                                    t0 &= proto.STATE_MINIMIZED
                                    if t0 == 0 then
                                        a5 = 1
                                    end
                                end
                            end
                        end

                        if a5 == 0 then
                            goto .next_s
                        end

                        // Bounds check: x <= lx < x + width && y <= ly < y + height
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.x]
                        t1:32 = mem32[a3 + pstate.SurfaceSlot.width]
                        if_arch x86
                            movsxd @t0, @t0:32
                            movsxd @t1, @t1:32
                        elseif_arch aarch64
                            sxtw @t0, @t0:32
                            sxtw @t1, @t1:32
                        end
                        if lx <s t0 then
                            goto .next_s
                        end
                        t0 += t1
                        if lx >=s t0 then
                            goto .next_s
                        end

                        t0:32 = mem32[a3 + pstate.SurfaceSlot.y]
                        t1:32 = mem32[a3 + pstate.SurfaceSlot.height]
                        if_arch x86
                            movsxd @t0, @t0:32
                            movsxd @t1, @t1:32
                        elseif_arch aarch64
                            sxtw @t0, @t0:32
                            sxtw @t1, @t1:32
                        end
                        if ly <s t0 then
                            goto .next_s
                        end
                        t0 += t1
                        if ly >=s t0 then
                            goto .next_s
                        end

                        // Pick highest z_order within this layer
                        t0:32 = mem32[a3 + pstate.SurfaceSlot.z_order]
                        if best_slot <s 0 then
                            best_slot := a2
                            best_z := t0
                        elseif t0 >=u best_z then
                            best_slot := a2
                            best_z := t0
                        end

                    .next_s:
                        a2 += 1
                    end

                    if best_slot >=s 0 then
                        r0 := best_slot
                        goto .done
                    end
                    pass += 1
                end
                r0 = pstate.SLOT_NONE
            .done:
            end
            ret
        end

    // set_focus(new_slot: i32) — updates focus, raises Z order, sends EVENT_FOCUS + EVENT_CONFIGURED
    align 4
    set_focus:
        do
            let new_s @ abi.s0, old_s @ abi.s1, slotp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                if_arch x86
                    movsxd @new_s, @a0:32
                elseif_arch aarch64
                    sxtw @new_s, @a0:32
                end

                addr @t0, pstate.comp
                old_s:32 = mem32[t0 + pstate.CompositorState.focused_slot]
                if_arch x86
                    movsxd @old_s, @old_s:32
                elseif_arch aarch64
                    sxtw @old_s, @old_s:32
                end

                if new_s == old_s then
                    // Still raise Z order if valid window
                    if new_s >=s 0 then
                        if new_s <s pstate.MAX_SURFACES then
                            a0 := new_s
                            invoke pstate.slot_ptr
                            slotp := r0
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.next_z_order]
                            t1 += 1
                            mem32[t0 + pstate.CompositorState.next_z_order] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.z_order] = t1:32
                        end
                    end
                    goto .done
                end

                // Unfocus old surface
                if old_s >=s 0 then
                    if old_s <s pstate.MAX_SURFACES then
                        a0 := old_s
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                            t1 = proto.STATE_FOCUSED
                            t1 = ~t1
                            t0 &= t1
                            mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                            a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                            a1 = proto.EVENT_FOCUS
                            a2 = 0
                            a3 = 0
                            invoke pstate.send_header

                            a0 := slotp
                            invoke pstate.send_configure

                            a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                            a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                            a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            a4 = pstate.SHADOW_MARGIN_PT
                            invoke pstate.add_dirty_logical
                        end
                    end
                end

                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.focused_slot] = new_s:32

                // Focus new surface
                if new_s >=s 0 then
                    if new_s <s pstate.MAX_SURFACES then
                        a0 := new_s
                        invoke pstate.slot_ptr
                        slotp := r0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.next_z_order]
                            t1 += 1
                            mem32[t0 + pstate.CompositorState.next_z_order] = t1:32
                            mem32[slotp + pstate.SurfaceSlot.z_order] = t1:32

                            t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                            t0 |= proto.STATE_FOCUSED
                            mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                            a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                            a1 = proto.EVENT_FOCUS
                            a2 = 0
                            a3 = 1
                            invoke pstate.send_header

                            a0 := slotp
                            invoke pstate.send_configure

                            a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                            a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                            a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                            a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                            a4 = pstate.SHADOW_MARGIN_PT
                            invoke pstate.add_dirty_logical
                        end
                    end
                end

                invoke pstate.broadcast_window_list
            .done:
            end
            ret
        end

    // send_pointer_event(slot_ptr, kind, px_x, px_y, button, press_serial)
    align 4
    send_pointer_event:
        do
            let slotp @ abi.s0, kind @ abi.s1, pxx @ abi.s2, pxy @ abi.s3, btn @ abi.s4, pser @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(ev: u8[proto.PointerEvent.SIZE], sc_q: u64, xq8: u64, yq8: u64), align 16
                slotp := a0
                kind := a1
                if_arch x86
                    movsxd @pxx, @a2:32
                    movsxd @pxy, @a3:32
                elseif_arch aarch64
                    sxtw @pxx, @a2:32
                    sxtw @pxy, @a3:32
                end
                btn := a4
                pser := a5

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a1

                // Surface origin in physical px -> local delta -> Q24.8 logical points
                a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxx
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.xq8] = r0

                a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxy
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.yq8] = r0

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_POINTER
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.PointerEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.serial] = pser:32
                t1 = 0
                mem32[t0 + proto.Header.aux] = t1:32

                mem32[t0 + proto.PointerEvent.kind] = kind:32
                t1 = mem64[stack + frame.xq8]
                mem32[t0 + proto.PointerEvent.x_q8] = t1:32
                t1 = mem64[stack + frame.yq8]
                mem32[t0 + proto.PointerEvent.y_q8] = t1:32
                mem32[t0 + proto.PointerEvent.button] = btn:32
                addr @a1, pstate.comp
                t1:32 = mem32[a1 + pstate.CompositorState.key_mods]
                mem32[t0 + proto.PointerEvent.modifiers] = t1:32
                mem32[t0 + proto.PointerEvent.press_serial] = pser:32
                t1 = 0
                mem32[t0 + proto.PointerEvent.scroll_y] = t1:32

                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.PointerEvent.SIZE
                invoke pstate.send_channel_bytes
            end
            ret
        end

    // send_scroll_event(slot_ptr, px_x, px_y, scroll_y)
    align 4
    send_scroll_event:
        do
            let slotp @ abi.s0, pxx @ abi.s1, pxy @ abi.s2, scy @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ev: u8[proto.PointerEvent.SIZE], sc_q: u64, xq8: u64, yq8: u64), align 16
                slotp := a0
                if_arch x86
                    movsxd @pxx, @a1:32
                    movsxd @pxy, @a2:32
                elseif_arch aarch64
                    sxtw @pxx, @a1:32
                    sxtw @pxy, @a2:32
                end
                scy := a3

                addr @t0, pstate.comp
                a1:32 = mem32[t0 + pstate.CompositorState.scale_q16]
                mem64[stack + frame.sc_q] = a1

                a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxx
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.xq8] = r0

                a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                a1 = mem64[stack + frame.sc_q]
                invoke math.scale_q16
                t0 := r0
                a0 := pxy
                a0 -= t0
                a1 = mem64[stack + frame.sc_q]
                invoke math.px_to_pt_q8
                mem64[stack + frame.yq8] = r0

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_POINTER
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.PointerEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                t1 = 0
                mem32[t0 + proto.Header.serial] = t1:32
                mem32[t0 + proto.Header.aux] = t1:32
                t1 = proto.POINTER_SCROLL
                mem32[t0 + proto.PointerEvent.kind] = t1:32
                t1 = mem64[stack + frame.xq8]
                mem32[t0 + proto.PointerEvent.x_q8] = t1:32
                t1 = mem64[stack + frame.yq8]
                mem32[t0 + proto.PointerEvent.y_q8] = t1:32
                t1 = 0
                mem32[t0 + proto.PointerEvent.button] = t1:32
                addr @a1, pstate.comp
                t1:32 = mem32[a1 + pstate.CompositorState.key_mods]
                mem32[t0 + proto.PointerEvent.modifiers] = t1:32
                t1 = 0
                mem32[t0 + proto.PointerEvent.press_serial] = t1:32
                mem32[t0 + proto.PointerEvent.scroll_y] = scy:32

                a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.PointerEvent.SIZE
                invoke pstate.send_channel_bytes
            end
            ret
        end

    // apply_window_state(slot_idx, req: proto.REQUEST_*)
    align 4
    apply_window_state:
        do
            let sidx @ abi.s0, req @ abi.s1, slotp @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 >=u pstate.MAX_SURFACES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                sidx := a0
                req := a1
                invoke pstate.slot_ptr
                slotp := r0
                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                if t0:32 <u 2 then
                    goto .done
                end

                // Resolve REQUEST_TOGGLE_MAX
                if req == proto.REQUEST_TOGGLE_MAX then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t0 &= proto.STATE_MAXIMIZED
                    if t0 ~= 0 then
                        req = proto.REQUEST_RESTORE
                    else
                        req = proto.REQUEST_MAXIMIZE
                    end
                end

                if req == proto.REQUEST_MINIMIZE then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t0 |= proto.STATE_MINIMIZED
                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                    a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                    a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                    a4 = pstate.SHADOW_MARGIN_PT
                    invoke pstate.add_dirty_logical

                    addr @t0, pstate.comp
                    t1:32 = mem32[t0 + pstate.CompositorState.focused_slot]
                    if t1:32 == sidx:32 then
                        a0 = pstate.SLOT_NONE
                        invoke set_focus
                    else
                        a0 := slotp
                        invoke pstate.send_configure
                        invoke pstate.broadcast_window_list
                    end
                elseif req == proto.REQUEST_MAXIMIZE then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t1 := t0
                    movi @a0, proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 &= a0
                    if t1 == 0 then
                        // Save pre-maximize geometry
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                        mem32[slotp + pstate.SurfaceSlot.saved_x] = a0:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                        mem32[slotp + pstate.SurfaceSlot.saved_y] = a0:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                        mem32[slotp + pstate.SurfaceSlot.saved_width] = a0:32
                        a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                        mem32[slotp + pstate.SurfaceSlot.saved_height] = a0:32
                    end
                    addr @a1, pstate.comp
                    a0:32 = mem32[a1 + pstate.CompositorState.work_x]
                    mem32[slotp + pstate.SurfaceSlot.x] = a0:32
                    a0:32 = mem32[a1 + pstate.CompositorState.work_y]
                    mem32[slotp + pstate.SurfaceSlot.y] = a0:32
                    a0:32 = mem32[a1 + pstate.CompositorState.work_w]
                    mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                    a0:32 = mem32[a1 + pstate.CompositorState.work_h]
                    mem32[slotp + pstate.SurfaceSlot.height] = a0:32

                    t1 = proto.STATE_MINIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 = ~t1
                    t0 &= t1
                    t0 |= proto.STATE_MAXIMIZED
                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                    a0 := slotp
                    invoke pstate.send_configure
                    invoke pstate.mark_full_repaint
                    invoke pstate.broadcast_window_list
                elseif req == proto.REQUEST_RESTORE then
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                    t1 = proto.STATE_MINIMIZED | proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                    t1 = ~t1
                    t0 &= t1
                    mem32[slotp + pstate.SurfaceSlot.states] = t0:32

                    a0:32 = mem32[slotp + pstate.SurfaceSlot.saved_width]
                    a1:32 = mem32[slotp + pstate.SurfaceSlot.saved_height]
                    if a0 >u 0 then
                        if a1 >u 0 then
                            a2:32 = mem32[slotp + pstate.SurfaceSlot.saved_x]
                            mem32[slotp + pstate.SurfaceSlot.x] = a2:32
                            a2:32 = mem32[slotp + pstate.SurfaceSlot.saved_y]
                            mem32[slotp + pstate.SurfaceSlot.y] = a2:32
                            mem32[slotp + pstate.SurfaceSlot.width] = a0:32
                            mem32[slotp + pstate.SurfaceSlot.height] = a1:32
                        end
                    end

                    a0 := slotp
                    invoke pstate.send_configure
                    invoke pstate.mark_full_repaint
                    invoke pstate.broadcast_window_list
                end
            .done:
            end
            ret
        end

    // switch_workspace(ws_idx: u32)
    align 4
    switch_workspace:
        do
            let ws @ abi.s0, best_s @ abi.s1, best_z @ abi.s2, i @ abi.s3
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                ws:32 := a0:32
                if ws >=u pstate.MAX_WORKSPACES then
                    ws = pstate.MAX_WORKSPACES - 1
                end
                addr @t0, pstate.comp
                mem32[t0 + pstate.CompositorState.active_workspace] = ws:32
                t1:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                a0 := ws
                a0 += 1
                if a0 >u t1 then
                    mem32[t0 + pstate.CompositorState.workspace_count] = a0:32
                end

                // Find highest-Z visible window on target workspace
                best_s = pstate.SLOT_NONE
                best_z = 0
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                        if t0:32 == proto.ROLE_WINDOW then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.workspace]
                            if t0:32 == ws:32 then
                                t0:32 = mem32[r0 + pstate.SurfaceSlot.states]
                                t0 &= proto.STATE_MINIMIZED
                                if t0 == 0 then
                                    t0:32 = mem32[r0 + pstate.SurfaceSlot.z_order]
                                    if best_s <s 0 then
                                        best_s := i
                                        best_z := t0
                                    elseif t0 >=u best_z then
                                        best_s := i
                                        best_z := t0
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end

                a0 := best_s
                invoke set_focus
                invoke pstate.mark_full_repaint
                invoke pstate.broadcast_window_list
            end
            ret
        end

    // toggle_overview() — toggles Multitasking View, updates windows & broadcasts SHELL_WINDOW_LIST
    align 4
    toggle_overview:
        do
            let i @ abi.s0
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, pstate.comp
                t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                t1 ^= 1
                mem32[t0 + pstate.CompositorState.overview_active] = t1:32

                // Cancel any active pointer grab
                t1 = pstate.GRAB_NONE
                mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                t1 = pstate.SLOT_NONE
                mem32[t0 + pstate.CompositorState.grab_slot] = t1:32

                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                        if t0:32 == proto.ROLE_WINDOW then
                            a0 := r0
                            invoke pstate.send_configure
                        end
                    end
                    i += 1
                end

                invoke pstate.mark_full_repaint
                invoke pstate.broadcast_window_list
            end
            ret
        end

    // dismiss_popovers(clicked_slot: i32) — sends EVENT_CLOSE_REQUESTED to open popovers other than clicked_slot
    align 4
    dismiss_popovers:
        do
            let keep @ abi.s0, i @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                if_arch x86
                    movsxd @keep, @a0:32
                elseif_arch aarch64
                    sxtw @keep, @a0:32
                end
                i = 0
                while i <u pstate.MAX_SURFACES do
                    if i ~= keep then
                        a0 := i
                        invoke pstate.slot_ptr
                        t0:32 = mem32[r0 + pstate.SurfaceSlot.in_use]
                        if t0:32 >=u 2 then
                            t0:32 = mem32[r0 + pstate.SurfaceSlot.role]
                            if t0:32 == proto.ROLE_POPOVER then
                                a0 = mem64[r0 + pstate.SurfaceSlot.channel]
                                a1 = proto.EVENT_CLOSE_REQUESTED
                                a2 = 0
                                a3 = 0
                                invoke pstate.send_header
                            end
                        end
                    end
                    i += 1
                end
            end
            ret
        end

    // handle_grab_motion(px_x: i32, px_y: i32)
    align 4
    handle_grab_motion:
        do
            let pxx @ abi.s0, pxy @ abi.s1, slotp @ abi.s2, dlt_x @ abi.s3, dlt_y @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(gmode: u64, gedges: u64, nx: u64, ny: u64, nw: u64, nh: u64, size_chg: u64, lx: u64, ly: u64), align 16
                if_arch x86
                    movsxd @pxx, @a0:32
                    movsxd @pxy, @a1:32
                elseif_arch aarch64
                    sxtw @pxx, @a0:32
                    sxtw @pxy, @a1:32
                end

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                mem64[stack + frame.gmode] = a0
                if a0 == pstate.GRAB_NONE then
                    goto .done
                end
                a1:32 = mem32[t0 + pstate.CompositorState.grab_edges]
                mem64[stack + frame.gedges] = a1
                sc_q:32 = mem32[t0 + pstate.CompositorState.scale_q16]

                a0:32 = mem32[t0 + pstate.CompositorState.grab_slot]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                if a0 <s 0 then
                    goto .done
                end
                if a0 >=s pstate.MAX_SURFACES then
                    goto .done
                end
                invoke pstate.slot_ptr
                slotp := r0
                t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                if t0:32 <u 2 then
                    goto .done
                end

                // Compute logical pointer delta from grab start
                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.grab_start_px_x]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                a2 := pxx
                a2 -= a0
                a0 := a2
                a1 := sc_q
                invoke math.px_to_pt
                dlt_x := r0

                addr @t0, pstate.comp
                a0:32 = mem32[t0 + pstate.CompositorState.grab_start_px_y]
                if_arch x86
                    movsxd @a0, @a0:32
                elseif_arch aarch64
                    sxtw @a0, @a0:32
                end
                a2 := pxy
                a2 -= a0
                a0 := a2
                a1 := sc_q
                invoke math.px_to_pt
                dlt_y := r0

                // Also compute logical pointer position for edge-snap tests
                a0 := pxx
                a1 := sc_q
                invoke math.px_to_pt
                mem64[stack + frame.lx] = r0
                a0 := pxy
                a1 := sc_q
                invoke math.px_to_pt
                mem64[stack + frame.ly] = r0

                // Mark old window bounds dirty
                a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                a4 = pstate.SHADOW_MARGIN_PT
                invoke pstate.add_dirty_logical

                t0 = mem64[stack + frame.gmode]
                if t0 == pstate.GRAB_MOVE then
                    addr @a2, pstate.comp
                    a0:32 = mem32[a2 + pstate.CompositorState.work_y]
                    a1:32 = mem32[a2 + pstate.CompositorState.work_w]
                    t0 = mem64[stack + frame.ly]
                    t1 := a0
                    t1 += 4
                    a3 = mem64[stack + frame.lx]
                    if t0 <=s t1 then
                        // Drag-to-top -> maximize snap!
                        t0:32 = mem32[a2 + pstate.CompositorState.work_x]
                        mem64[stack + frame.nx] = t0
                        mem64[stack + frame.ny] = a0
                        mem64[stack + frame.nw] = a1
                        t0:32 = mem32[a2 + pstate.CompositorState.work_h]
                        mem64[stack + frame.nh] = t0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        t1 = proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                        t1 = ~t1
                        t0 &= t1
                        t0 |= proto.STATE_MAXIMIZED
                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                    elseif a3 <=s 4 then
                        // Drag-to-left edge -> half-screen left tile!
                        t0:32 = mem32[a2 + pstate.CompositorState.work_x]
                        mem64[stack + frame.nx] = t0
                        mem64[stack + frame.ny] = a0
                        t0 := a1
                        t0 >>= 1
                        mem64[stack + frame.nw] = t0
                        t0:32 = mem32[a2 + pstate.CompositorState.work_h]
                        mem64[stack + frame.nh] = t0
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                        t1 = proto.STATE_MAXIMIZED | proto.STATE_TILED_RIGHT
                        t1 = ~t1
                        t0 &= t1
                        t0 |= proto.STATE_TILED_LEFT
                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                    else
                        t1 := a1
                        t1 -= 5
                        if a3 >=s t1 then
                            // Drag-to-right edge -> half-screen right tile!
                            t0 := a1
                            t0 >>= 1
                            a3:32 = mem32[a2 + pstate.CompositorState.work_x]
                            a3 += t0
                            mem64[stack + frame.nx] = a3
                            mem64[stack + frame.ny] = a0
                            a3 := a1
                            a3 -= t0
                            mem64[stack + frame.nw] = a3
                            t0:32 = mem32[a2 + pstate.CompositorState.work_h]
                            mem64[stack + frame.nh] = t0
                            t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                            t1 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT
                            t1 = ~t1
                            t0 &= t1
                            t0 |= proto.STATE_TILED_RIGHT
                            mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                        else
                            // Smooth free drag move
                            t0:32 = mem32[a2 + pstate.CompositorState.grab_orig_x]
                            t1:32 = mem32[a2 + pstate.CompositorState.grab_orig_y]
                            if_arch x86
                                movsxd @t0, @t0:32
                                movsxd @t1, @t1:32
                            elseif_arch aarch64
                                sxtw @t0, @t0:32
                                sxtw @t1, @t1:32
                            end
                            t0 += dlt_x
                            t1 += dlt_y
                            if t1 <s a0 then
                                t1 := a0
                            end
                            mem64[stack + frame.nx] = t0
                            mem64[stack + frame.ny] = t1
                            t0:32 = mem32[a2 + pstate.CompositorState.grab_orig_w]
                            mem64[stack + frame.nw] = t0
                            t0:32 = mem32[a2 + pstate.CompositorState.grab_orig_h]
                            mem64[stack + frame.nh] = t0

                            t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                            t1 = proto.STATE_MAXIMIZED | proto.STATE_TILED_LEFT | proto.STATE_TILED_RIGHT
                            t1 = ~t1
                            t0 &= t1
                            mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                        end
                    end
                else
                    // GRAB_RESIZE: 8-edge anchored resize (opposite edge stays strictly pinned!)
                    addr @a2, pstate.comp
                    a0:32 = mem32[a2 + pstate.CompositorState.grab_orig_x]
                    a1:32 = mem32[a2 + pstate.CompositorState.grab_orig_w]
                    if_arch x86
                        movsxd @a0, @a0:32
                        movsxd @a1, @a1:32
                    elseif_arch aarch64
                        sxtw @a0, @a0:32
                        sxtw @a1, @a1:32
                    end
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.min_width]
                    if a3 <s 64 then
                        a3 = 64
                    end

                    t0 = mem64[stack + frame.gedges]
                    t1 := t0
                    t1 &= proto.EDGE_LEFT
                    if t1 ~= 0 then
                        // Right edge pinned: right = orig_x + orig_w; nw = max(min_w, orig_w - dlt_x); nx = right - nw
                        a4 := a0
                        a4 += a1
                        a1 -= dlt_x
                        if a1 <s a3 then
                            a1 := a3
                        end
                        a0 := a4
                        a0 -= a1
                    else
                        t1 := t0
                        t1 &= proto.EDGE_RIGHT
                        if t1 ~= 0 then
                            a1 += dlt_x
                            if a1 <s a3 then
                                a1 := a3
                            end
                        end
                    end
                    mem64[stack + frame.nx] = a0
                    mem64[stack + frame.nw] = a1

                    a0:32 = mem32[a2 + pstate.CompositorState.grab_orig_y]
                    a1:32 = mem32[a2 + pstate.CompositorState.grab_orig_h]
                    if_arch x86
                        movsxd @a0, @a0:32
                        movsxd @a1, @a1:32
                    elseif_arch aarch64
                        sxtw @a0, @a0:32
                        sxtw @a1, @a1:32
                    end
                    a3:32 = mem32[slotp + pstate.SurfaceSlot.min_height]
                    if a3 <s 48 then
                        a3 = 48
                    end

                    t0 = mem64[stack + frame.gedges]
                    t1 := t0
                    t1 &= proto.EDGE_TOP
                    if t1 ~= 0 then
                        // Bottom edge pinned: bottom = orig_y + orig_h; nh = max(min_h, orig_h - dlt_y); ny = bottom - nh
                        a4 := a0
                        a4 += a1
                        a1 -= dlt_y
                        if a1 <s a3 then
                            a1 := a3
                        end
                        a0 := a4
                        a0 -= a1
                    else
                        t1 := t0
                        t1 &= proto.EDGE_BOTTOM
                        if t1 ~= 0 then
                            a1 += dlt_y
                            if a1 <s a3 then
                                a1 := a3
                            end
                        end
                    end
                    mem64[stack + frame.ny] = a0
                    mem64[stack + frame.nh] = a1
                end

                // Check if width or height changed
                t0 = 0
                mem64[stack + frame.size_chg] = t0
                a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a1 = mem64[stack + frame.nw]
                if a0:32 ~= a1:32 then
                    t0 = 1
                    mem64[stack + frame.size_chg] = t0
                end
                a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                a1 = mem64[stack + frame.nh]
                if a0:32 ~= a1:32 then
                    t0 = 1
                    mem64[stack + frame.size_chg] = t0
                end

                // Commit geometry
                t0 = mem64[stack + frame.nx]
                mem32[slotp + pstate.SurfaceSlot.x] = t0:32
                t0 = mem64[stack + frame.ny]
                mem32[slotp + pstate.SurfaceSlot.y] = t0:32
                t0 = mem64[stack + frame.nw]
                mem32[slotp + pstate.SurfaceSlot.width] = t0:32
                t0 = mem64[stack + frame.nh]
                mem32[slotp + pstate.SurfaceSlot.height] = t0:32

                // Mark new window bounds dirty
                a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                a1:32 = mem32[slotp + pstate.SurfaceSlot.y]
                a2:32 = mem32[slotp + pstate.SurfaceSlot.width]
                a3:32 = mem32[slotp + pstate.SurfaceSlot.height]
                a4 = pstate.SHADOW_MARGIN_PT
                invoke pstate.add_dirty_logical

                t0 = mem64[stack + frame.size_chg]
                if t0 ~= 0 then
                    a0 := slotp
                    invoke pstate.send_configure
                    invoke pstate.broadcast_window_list
                end
            .done:
            end
            ret
        end

    // handle_overview_click(px_x: i32, px_y: i32) — selects clicked window thumbnail or workspace pill
    align 4
    handle_overview_click:
        do
            let pxx @ abi.s0, pxy @ abi.s1, i @ abi.s2, slotp @ abi.s3, cols @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                if_arch x86
                    movsxd @pxx, @a0:32
                    movsxd @pxy, @a1:32
                elseif_arch aarch64
                    sxtw @pxx, @a0:32
                    sxtw @pxy, @a1:32
                end

                // 1. Check workspace pills at bottom
                addr @t0, pstate.comp
                cols:32 = mem32[t0 + pstate.CompositorState.workspace_count]
                if cols == 0 then
                    cols = 1
                end
                a0:32 = mem32[t0 + pstate.CompositorState.screen_h]
                if a0 >u 48 then
                    a0 -= 48
                else
                    a0 = 0
                end
                if pxy >=s a0 then
                    a1 := a0
                    a1 += 20
                    if pxy <=s a1 then
                        a0 := cols
                        a1 = 52
                        a0 *= a1
                        a0 -= 12
                        t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                        if t1 >u a0 then
                            t1 -= a0
                            t1 >>= 1
                        else
                            t1 = 0
                        end
                        i = 0
                        while i <u cols do
                            a0 := i
                            a1 = 52
                            a0 *= a1
                            a0 += t1
                            if pxx >=s a0 then
                                a1 := a0
                                a1 += 40
                                if pxx <s a1 then
                                    a0 := i
                                    invoke switch_workspace
                                    goto .done
                                end
                            end
                            i += 1
                        end
                    end
                end

                // 2. Check window thumbnail bounds (overview_x/y/w/h)
                i = 0
                while i <u pstate.MAX_SURFACES do
                    a0 := i
                    invoke pstate.slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + pstate.SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + pstate.SurfaceSlot.overview_w]
                        t1:32 = mem32[slotp + pstate.SurfaceSlot.overview_h]
                        if t0 >u 0 then
                            if t1 >u 0 then
                                a0:32 = mem32[slotp + pstate.SurfaceSlot.overview_x]
                                a1:32 = mem32[slotp + pstate.SurfaceSlot.overview_y]
                                if pxx >=s a0 then
                                    a0 += t0
                                    if pxx <s a0 then
                                        if pxy >=s a1 then
                                            a1 += t1
                                            if pxy <s a1 then
                                                // Clicked this thumbnail -> exit overview, restore if minimized, focus it!
                                                addr @t0, pstate.comp
                                                t1 = 0
                                                mem32[t0 + pstate.CompositorState.overview_active] = t1:32
                                                t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                                t0 &= proto.STATE_MINIMIZED
                                                if t0 ~= 0 then
                                                    a0 := i
                                                    a1 = proto.REQUEST_RESTORE
                                                    invoke apply_window_state
                                                end
                                                a0 := i
                                                invoke set_focus
                                                invoke pstate.mark_full_repaint
                                                invoke pstate.broadcast_window_list
                                                goto .done
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end
            .done:
            end
            ret
        end

    // drain_hardware_input() — drains DEV_OP_INPUT_READ batches, routes pointer/keyboard/hotkeys
    align 4
    drain_hardware_input:
        do
            let cnt @ abi.s0, idx @ abi.s1, evp @ abi.s2, slotp @ abi.s3, hit_s @ abi.s4, sc_q @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            addr @t0, pstate.comp
            t1:32 = mem32[t0 + pstate.CompositorState.has_input]
            if t1:32 == 0 then
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(kev: u8[proto.KeyEvent.SIZE], pxx: u64, pxy: u64, lx: u64, ly: u64, hid: u64, mods: u64, kflg: u64, utf_s: u64), align 16
            .read_more:
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, pstate.HANDLE_INPUT
                a2 = devt.DEV_OP_INPUT_READ
                addr @a3, hw_ev_buf
                a4 = 16
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                cnt := r0
                if cnt == 0 then
                    goto .done
                end

                idx = 0
                while idx <u cnt do
                    evp := idx
                    movi @t0, devt.InputEvent.SIZE
                    evp *= t0
                    addr @t0, hw_ev_buf
                    evp += t0

                    a0 = mem16[evp + devt.InputEvent.kind]
                    // Track latest modifier mask from hardware
                    t0:32 = mem32[evp + devt.InputEvent.mods]
                    addr @t1, pstate.comp
                    mem32[t1 + pstate.CompositorState.key_mods] = t0:32
                    sc_q:32 = mem32[t1 + pstate.CompositorState.scale_q16]

                    if a0 == devt.IN_OVERFLOW_RESET then
                        // Peek snapshot epoch then ack it cleanly
                        a0 = sc.SYS_DEV_CONTROL
                        movi @a1, pstate.HANDLE_INPUT
                        a2 = devt.DEV_OP_INPUT_SNAPSHOT
                        addr @a3, hw_ovf_buf
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            addr @t0, hw_ovf_buf
                            a4 = mem64[t0 + devt.InputOverflowSnapshot.epoch]
                            a0 = sc.SYS_DEV_CONTROL
                            movi @a1, pstate.HANDLE_INPUT
                            a2 = devt.DEV_OP_INPUT_SNAPSHOT
                            addr @a3, hw_ovf_buf
                            a5 = 0
                            invoke usys.u_syscall5
                            addr @t0, hw_ovf_buf
                            addr @t1, pstate.comp
                            a0:32 = mem32[t0 + devt.InputOverflowSnapshot.btn_mask]
                            mem32[t1 + pstate.CompositorState.btn_mask] = a0:32
                            a0:32 = mem32[t0 + devt.InputOverflowSnapshot.mods]
                            mem32[t1 + pstate.CompositorState.key_mods] = a0:32
                            a0 = pstate.GRAB_NONE
                            mem32[t1 + pstate.CompositorState.grab_mode] = a0:32
                        end

                    elseif a0 == devt.IN_POINTER_MOVE then
                        addr @t0, pstate.comp
                        a1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                        a2:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                        if_arch x86
                            movsxd @a1, @a1:32
                            movsxd @a2, @a2:32
                        elseif_arch aarch64
                            sxtw @a1, @a1:32
                            sxtw @a2, @a2:32
                        end
                        mem64[stack + frame.pxx] = a1
                        mem64[stack + frame.pxy] = a2

                        t1 = mem16[evp + devt.InputEvent.flags]
                        t1 &= devt.PTR_F_ABS
                        if t1 ~= 0 then
                            // Scale 0..32767 -> 0..screen_w-1, 0..screen_h-1
                            a0:32 = mem32[evp + devt.InputEvent.c]
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.screen_w]
                            if t1 >u 1 then
                                t1 -= 1
                            end
                            a0 *= t1
                            movi @t1, 16383
                            a0 += t1
                            movi @a1, 32767
                            invoke math.divide_unsigned_64
                            mem64[stack + frame.pxx] = r0

                            a0:32 = mem32[evp + devt.InputEvent.d]
                            addr @t0, pstate.comp
                            t1:32 = mem32[t0 + pstate.CompositorState.screen_h]
                            if t1 >u 1 then
                                t1 -= 1
                            end
                            a0 *= t1
                            movi @t1, 16383
                            a0 += t1
                            movi @a1, 32767
                            invoke math.divide_unsigned_64
                            mem64[stack + frame.pxy] = r0
                        end

                        // Apply relative deltas (a = dx, b = dy)
                        a0:32 = mem32[evp + devt.InputEvent.a]
                        a1:32 = mem32[evp + devt.InputEvent.b]
                        if_arch x86
                            movsxd @a0, @a0:32
                            movsxd @a1, @a1:32
                        elseif_arch aarch64
                            sxtw @a0, @a0:32
                            sxtw @a1, @a1:32
                        end
                        t0 = mem64[stack + frame.pxx]
                        t0 += a0
                        t1 = mem64[stack + frame.pxy]
                        t1 += a1

                        // Clamp to [0, screen_w - 1] x [0, screen_h - 1]
                        if t0 <s 0 then
                            t0 = 0
                        end
                        if t1 <s 0 then
                            t1 = 0
                        end
                        addr @a2, pstate.comp
                        a3:32 = mem32[a2 + pstate.CompositorState.screen_w]
                        a3 -= 1
                        if t0 >s a3 then
                            t0 := a3
                        end
                        a3:32 = mem32[a2 + pstate.CompositorState.screen_h]
                        a3 -= 1
                        if t1 >s a3 then
                            t1 := a3
                        end
                        mem32[a2 + pstate.CompositorState.pointer_px_x] = t0:32
                        mem32[a2 + pstate.CompositorState.pointer_px_y] = t1:32
                        mem64[stack + frame.pxx] = t0
                        mem64[stack + frame.pxy] = t1
                        a3 = 1
                        mem32[a2 + pstate.CompositorState.needs_compose] = a3:32

                        a3:32 = mem32[a2 + pstate.CompositorState.grab_mode]
                        if a3:32 ~= pstate.GRAB_NONE then
                            a0 := t0
                            a1 := t1
                            invoke handle_grab_motion
                        else
                            a3:32 = mem32[a2 + pstate.CompositorState.overview_active]
                            if a3:32 == 0 then
                                // Logical hit test & hover enter/move/leave delivery
                                a0 = mem64[stack + frame.pxx]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.lx] = r0
                                a0 = mem64[stack + frame.pxy]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.ly] = r0

                                a0 = mem64[stack + frame.lx]
                                a1 = mem64[stack + frame.ly]
                                invoke hit_test_logical
                                hit_s := r0

                                addr @t0, pstate.comp
                                a0:32 = mem32[t0 + pstate.CompositorState.hover_slot]
                                if_arch x86
                                    movsxd @a0, @a0:32
                                elseif_arch aarch64
                                    sxtw @a0, @a0:32
                                end
                                if a0 ~= hit_s then
                                    if a0 >=s 0 then
                                        if a0 <s pstate.MAX_SURFACES then
                                            invoke pstate.slot_ptr
                                            a0 := r0
                                            a1 = proto.POINTER_LEAVE
                                            a2 = mem64[stack + frame.pxx]
                                            a3 = mem64[stack + frame.pxy]
                                            a4 = 0
                                            a5 = 0
                                            invoke send_pointer_event
                                        end
                                    end
                                    addr @t0, pstate.comp
                                    mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32
                                    if hit_s >=s 0 then
                                        a0 := hit_s
                                        invoke pstate.slot_ptr
                                        a0 := r0
                                        a1 = proto.POINTER_ENTER
                                        a2 = mem64[stack + frame.pxx]
                                        a3 = mem64[stack + frame.pxy]
                                        a4 = 0
                                        a5 = 0
                                        invoke send_pointer_event
                                    end
                                elseif hit_s >=s 0 then
                                    a0 := hit_s
                                    invoke pstate.slot_ptr
                                    a0 := r0
                                    a1 = proto.POINTER_MOVE
                                    a2 = mem64[stack + frame.pxx]
                                    a3 = mem64[stack + frame.pxy]
                                    a4 = 0
                                    a5 = 0
                                    invoke send_pointer_event
                                end
                            end
                        end

                    elseif a0 == devt.IN_POINTER_BTN then
                        // Update authoritative button mask from ev.c
                        addr @t0, pstate.comp
                        a1:32 = mem32[evp + devt.InputEvent.c]
                        mem32[t0 + pstate.CompositorState.btn_mask] = a1:32
                        a2:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                        a3:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                        mem64[stack + frame.pxx] = a2
                        mem64[stack + frame.pxy] = a3

                        a1 = mem16[evp + devt.InputEvent.flags]
                        a1 &= devt.KEY_DOWN
                        if a1 ~= 0 then
                            // Button PRESS
                            a2:32 = mem32[t0 + pstate.CompositorState.overview_active]
                            if a2:32 ~= 0 then
                                a0 = mem64[stack + frame.pxx]
                                a1 = mem64[stack + frame.pxy]
                                invoke handle_overview_click
                            else
                                a0 = mem64[stack + frame.pxx]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.lx] = r0
                                a0 = mem64[stack + frame.pxy]
                                a1 := sc_q
                                invoke math.px_to_pt
                                mem64[stack + frame.ly] = r0

                                a0 = mem64[stack + frame.lx]
                                a1 = mem64[stack + frame.ly]
                                invoke hit_test_logical
                                hit_s := r0

                                // Dismiss open popovers if click landed outside them
                                a0 := hit_s
                                invoke dismiss_popovers

                                addr @t0, pstate.comp
                                mem32[t0 + pstate.CompositorState.hover_slot] = hit_s:32

                                if hit_s >=s 0 then
                                    a0 := hit_s
                                    invoke pstate.slot_ptr
                                    slotp := r0

                                    // Bump authoritative press_serial
                                    addr @t0, pstate.comp
                                    t1:32 = mem32[t0 + pstate.CompositorState.next_press_serial]
                                    t1 += 1
                                    if t1 == 0 then
                                        t1 = 1
                                    end
                                    mem32[t0 + pstate.CompositorState.next_press_serial] = t1:32
                                    mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32

                                    // Focus window/dialog/key-grab surface on click
                                    a0:32 = mem32[slotp + pstate.SurfaceSlot.role]
                                    a1 = 0
                                    if a0:32 == proto.ROLE_WINDOW then
                                        a1 = 1
                                    elseif a0:32 == proto.ROLE_DIALOG then
                                        a1 = 1
                                    else
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.surface_flags]
                                        a0 &= proto.FLAG_KEY_GRAB
                                        if a0 ~= 0 then
                                            a1 = 1
                                        end
                                    end
                                    if a1 ~= 0 then
                                        a0 := hit_s
                                        invoke set_focus
                                    end

                                    a0 := slotp
                                    a1 = proto.POINTER_DOWN
                                    a2 = mem64[stack + frame.pxx]
                                    a3 = mem64[stack + frame.pxy]
                                    a4:32 = mem32[evp + devt.InputEvent.code]
                                    a5:32 = mem32[slotp + pstate.SurfaceSlot.press_serial]
                                    invoke send_pointer_event
                                end
                            end
                        else
                            // Button RELEASE
                            addr @t0, pstate.comp
                            a2:32 = mem32[t0 + pstate.CompositorState.grab_mode]
                            if a2:32 ~= pstate.GRAB_NONE then
                                a3:32 = mem32[t0 + pstate.CompositorState.grab_slot]
                                t1 = pstate.GRAB_NONE
                                mem32[t0 + pstate.CompositorState.grab_mode] = t1:32
                                t1 = pstate.SLOT_NONE
                                mem32[t0 + pstate.CompositorState.grab_slot] = t1:32
                                if a3 <u pstate.MAX_SURFACES then
                                    a0 := a3
                                    invoke pstate.slot_ptr
                                    slotp := r0
                                    t1 = 0
                                    mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32
                                    if a2:32 == pstate.GRAB_MOVE then
                                        // Log `[porygon] moved <title> to X,Y\n`
                                        addr @a0, str_moved_pfx
                                        invoke pstate.log_cstr
                                        a0 := slotp
                                        a0 += pstate.SurfaceSlot.title
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                        invoke pstate.log_bytes
                                        addr @a0, str_moved_to
                                        invoke pstate.log_cstr
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.x]
                                        if_arch x86
                                            movsxd @a0, @a0:32
                                        elseif_arch aarch64
                                            sxtw @a0, @a0:32
                                        end
                                        invoke pstate.log_i64_dec
                                        addr @a0, str_comma
                                        invoke pstate.log_cstr
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.y]
                                        if_arch x86
                                            movsxd @a0, @a0:32
                                        elseif_arch aarch64
                                            sxtw @a0, @a0:32
                                        end
                                        invoke pstate.log_i64_dec
                                        addr @a0, str_nl
                                        invoke pstate.log_cstr
                                    else
                                        // Clear STATE_RESIZING & send final EVENT_CONFIGURED
                                        t0:32 = mem32[slotp + pstate.SurfaceSlot.states]
                                        t1 = proto.STATE_RESIZING
                                        t1 = ~t1
                                        t0 &= t1
                                        mem32[slotp + pstate.SurfaceSlot.states] = t0:32
                                        a0 := slotp
                                        invoke pstate.send_configure

                                        // Log `[porygon] resized <title> to WxH\n`
                                        addr @a0, str_resized_pfx
                                        invoke pstate.log_cstr
                                        a0 := slotp
                                        a0 += pstate.SurfaceSlot.title
                                        a1:32 = mem32[slotp + pstate.SurfaceSlot.title_len]
                                        invoke pstate.log_bytes
                                        addr @a0, str_moved_to
                                        invoke pstate.log_cstr
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.width]
                                        invoke pstate.log_u64_dec
                                        addr @a0, str_x
                                        invoke pstate.log_cstr
                                        a0:32 = mem32[slotp + pstate.SurfaceSlot.height]
                                        invoke pstate.log_u64_dec
                                        addr @a0, str_nl
                                        invoke pstate.log_cstr
                                    end
                                end
                            else
                                a0:32 = mem32[t0 + pstate.CompositorState.hover_slot]
                                if_arch x86
                                    movsxd @a0, @a0:32
                                elseif_arch aarch64
                                    sxtw @a0, @a0:32
                                end
                                if a0 >=s 0 then
                                    if a0 <s pstate.MAX_SURFACES then
                                        invoke pstate.slot_ptr
                                        slotp := r0
                                        t1 = 0
                                        mem32[slotp + pstate.SurfaceSlot.press_serial] = t1:32
                                        a0 := slotp
                                        a1 = proto.POINTER_UP
                                        a2 = mem64[stack + frame.pxx]
                                        a3 = mem64[stack + frame.pxy]
                                        a4:32 = mem32[evp + devt.InputEvent.code]
                                        a5 = 0
                                        invoke send_pointer_event
                                    end
                                end
                            end
                        end

                    elseif a0 == devt.IN_POINTER_WHEEL then
                        addr @t0, pstate.comp
                        a0:32 = mem32[t0 + pstate.CompositorState.hover_slot]
                        if_arch x86
                            movsxd @a0, @a0:32
                        elseif_arch aarch64
                            sxtw @a0, @a0:32
                        end
                        if a0 >=s 0 then
                            if a0 <s pstate.MAX_SURFACES then
                                invoke pstate.slot_ptr
                                a0 := r0
                                addr @t0, pstate.comp
                                a1:32 = mem32[t0 + pstate.CompositorState.pointer_px_x]
                                a2:32 = mem32[t0 + pstate.CompositorState.pointer_px_y]
                                a3:32 = mem32[evp + devt.InputEvent.b]
                                invoke send_scroll_event
                            end
                        end

                    elseif a0 == devt.IN_KEY then
                        a1:32 = mem32[evp + devt.InputEvent.code]
                        a1 &= 0xFFFF
                        mem64[stack + frame.hid] = a1
                        a2:32 = mem32[evp + devt.InputEvent.mods]
                        mem64[stack + frame.mods] = a2
                        a3 = mem16[evp + devt.InputEvent.flags]
                        mem64[stack + frame.kflg] = a3

                        // Check compositor global hotkeys on KEY_DOWN
                        t0 := a3
                        t0 &= devt.KEY_DOWN
                        if t0 ~= 0 then
                            t1 := a2
                            t1 &= devt.MOD_SUPER
                            if t1 ~= 0 then
                                if a1 == HID_KEY_S then
                                    invoke toggle_overview
                                    goto .next_ev
                                elseif a1 == HID_KEY_LEFT then
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                    if a0 >u 0 then
                                        a0 -= 1
                                        invoke switch_workspace
                                    end
                                    goto .next_ev
                                elseif a1 == HID_KEY_RIGHT then
                                    addr @t0, pstate.comp
                                    a0:32 = mem32[t0 + pstate.CompositorState.active_workspace]
                                    a0 += 1
                                    if a0 <u pstate.MAX_WORKSPACES then
                                        invoke switch_workspace
                                    end
                                    goto .next_ev
                                end
                            end
                            if a1 == HID_KEY_ESC then
                                addr @t0, pstate.comp
                                t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                                if t1:32 ~= 0 then
                                    invoke toggle_overview
                                    goto .next_ev
                                end
                            end
                        end

                        // Forward EVENT_KEY to focused surface (if any and not in overview)
                        addr @t0, pstate.comp
                        t1:32 = mem32[t0 + pstate.CompositorState.overview_active]
                        if t1:32 == 0 then
                            a0:32 = mem32[t0 + pstate.CompositorState.focused_slot]
                            if_arch x86
                                movsxd @a0, @a0:32
                            elseif_arch aarch64
                                sxtw @a0, @a0:32
                            end
                            if a0 >=s 0 then
                                if a0 <s pstate.MAX_SURFACES then
                                    invoke pstate.slot_ptr
                                    slotp := r0
                                    a0 = mem64[stack + frame.hid]
                                    a1 = mem64[stack + frame.mods]
                                    invoke hid_to_utf32
                                    mem64[stack + frame.utf_s] = r0

                                    invoke usys.u_clock_monotonic
                                    a5 := r0            // timestamp_ns

                                    addr_stack @t0, frame.kev
                                    t1 = proto.EVENT_KEY
                                    mem16[t0 + proto.Header.kind] = t1
                                    t1 = 0
                                    mem16[t0 + proto.Header.flags] = t1
                                    t1 = proto.KeyEvent.SIZE
                                    mem32[t0 + proto.Header.size] = t1:32
                                    t1 = 0
                                    mem32[t0 + proto.Header.serial] = t1:32
                                    mem32[t0 + proto.Header.aux] = t1:32

                                    t1 = mem64[stack + frame.hid]
                                    mem32[t0 + proto.KeyEvent.hid_code] = t1:32
                                    t1 = mem64[stack + frame.utf_s]
                                    mem32[t0 + proto.KeyEvent.utf32] = t1:32
                                    t1 = mem64[stack + frame.mods]
                                    mem32[t0 + proto.KeyEvent.modifiers] = t1:32
                                    t1 = mem64[stack + frame.kflg]
                                    // Protocol v1 KeyEvent.key_flags: KEY_DOWN / KEY_REPEAT / 0 = up
                                    a3 := t1
                                    a3 &= devt.KEY_UP
                                    if a3 ~= 0 then
                                        t1 = 0
                                    end
                                    mem32[t0 + proto.KeyEvent.key_flags] = t1:32
                                    mem64[t0 + proto.KeyEvent.timestamp_ns] = a5

                                    a0 = mem64[slotp + pstate.SurfaceSlot.channel]
                                    addr_stack @a1, frame.kev
                                    a2 = proto.KeyEvent.SIZE
                                    invoke pstate.send_channel_bytes
                                end
                            end
                        end
                    end

                .next_ev:
                    idx += 1
                end
                goto .read_more
            .done:
            end
            ret
        end

end
