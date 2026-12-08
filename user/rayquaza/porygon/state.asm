// user/rayquaza/porygon/state.asm — Porygon Compositor State, Surface Table & Core Helpers
// Pure Dual-Arch Kyogre Assembly (`sysv_x64` + `aapcs64`), 100% PIC, pure integer (`--no-simd`).
// Zero bytes emitted on import.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/sys_types.asm" as st
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/rayquaza/protocol.asm" as proto

if_arch x86
    bits 64
end

// ============================================================================
// Pre-Wired Porygon Handle Slots & Port Correlation Keys
// ============================================================================

HANDLE_SELF_PROC       = (1 << 16) | 0
HANDLE_SELF_SPACE      = (1 << 16) | 1
HANDLE_SELF_JOB        = (1 << 16) | 2
HANDLE_DISPLAY         = (1 << 16) | 3
HANDLE_INPUT           = (1 << 16) | 4
HANDLE_SHELL           = (1 << 16) | 5
HANDLE_ASSETS          = (1 << 16) | 6
HANDLE_SERIAL          = (1 << 16) | 7

KEY_SHELL              = 1
KEY_INPUT              = 2
KEY_PRESENT            = 3
KEY_RETRY_TIMER        = 4
KEY_CLIENT_BASE        = 0x100

MAX_SURFACES           = proto.MAX_SURFACES
MAX_WORKSPACES         = proto.MAX_WORKSPACES
DEFAULT_WORKSPACES     = 2
MAX_DIRTY_RECTS        = 16
CURSOR_LOGICAL_PT      = 24
CURSOR_MAX_PX          = 96
SHADOW_MARGIN_PT       = 28

GRAB_NONE              = 0
GRAB_MOVE              = 1
GRAB_RESIZE            = 2

SLOT_NONE              = -1

// ============================================================================
// Frozen Internal State Layouts (Compile-Time Verified)
// ============================================================================

struct SurfaceSlot, layout=c
    in_use:              u32        // +0x000  0=free, 1=channel bound, 2=MSG_OPEN complete
    surface_id:          u32        // +0x004  unique monotonic surface id (>= 1)
    role:                u32        // +0x008  proto.ROLE_*
    anchor:              u32        // +0x00C  ANCHOR_* (panel) or anchor_x (popover)
    exclusive_zone:      u32        // +0x010  reserved pt (panel) or anchor_y (popover)
    corner_radius:       u32        // +0x014  logical corner radius pt
    surface_flags:       u32        // +0x018  proto.FLAG_*
    states:              u32        // +0x01C  proto.STATE_*
    workspace:           u32        // +0x020  0..MAX_WORKSPACES-1
    parent_id:           u32        // +0x024  parent surface_id (popover/dialog)
    z_order:             u32        // +0x028  monotonic stacking rank
    config_serial:       u32        // +0x02C  last sent ConfigureEvent serial
    x:                   i32        // +0x030  logical X (pt)
    y:                   i32        // +0x034  logical Y (pt)
    width:               i32        // +0x038  logical width (pt)
    height:              i32        // +0x03C  logical height (pt)
    min_width:           i32        // +0x040  minimum logical width (pt)
    min_height:          i32        // +0x044  minimum logical height (pt)
    saved_x:             i32        // +0x048  pre-maximize/tile X (pt)
    saved_y:             i32        // +0x04C  pre-maximize/tile Y (pt)
    saved_width:         i32        // +0x050  pre-maximize/tile width (pt)
    saved_height:        i32        // +0x054  pre-maximize/tile height (pt)
    panel_visible:       u32        // +0x058  1=visible, 0=hidden (ROLE_PANEL)
    press_serial:        u32        // +0x05C  live left-button press serial on this surface
    channel:             u64        // +0x060  private client ChannelEnd handle
    act_vmo:             u64        // +0x068  active RO VmObj handle
    act_va:              u64        // +0x070  mapped active pool VA
    act_map_bytes:       u64        // +0x078  mapped active pool byte length (page-aligned)
    act_slot_stride:     u64        // +0x080  byte stride between buffer slot 0 & slot 1
    act_width:           u32        // +0x088  active physical width (px)
    act_height:          u32        // +0x08C  active physical height (px)
    act_stride_bytes:    u32        // +0x090  active row stride (bytes)
    act_buf_count:       u32        // +0x094  1 or 2
    act_pixel_fmt:       u32        // +0x098  proto.PIXEL_*
    act_slot_idx:        u32        // +0x09C  currently presented slot (0 or 1)
    pend_vmo:            u64        // +0x0A0  pending staged RO VmObj handle
    pend_va:             u64        // +0x0A8  mapped pending pool VA
    pend_map_bytes:      u64        // +0x0B0  mapped pending pool byte length
    pend_slot_stride:    u64        // +0x0B8  pending slot stride
    pend_width:          u32        // +0x0C0
    pend_height:         u32        // +0x0C4
    pend_stride_bytes:   u32        // +0x0C8
    pend_buf_count:      u32        // +0x0CC
    pend_pixel_fmt:      u32        // +0x0D0
    pend_ready:          u32        // +0x0D4  1 if pending pool is waiting for MSG_PRESENT
    last_frame_serial:   u32        // +0x0D8  frame serial from latest MSG_PRESENT
    has_presented:       u32        // +0x0DC  1 once at least one frame was presented
    pending_notify:      u32        // +0x0E0  1 while awaiting post-compose FRAME_SHOWN + BUFFER_RELEASED
    title_len:           u32        // +0x0E4  0..47
    app_id_len:          u32        // +0x0E8  0..47
    _pad0:               u32        // +0x0EC
    overview_x:          i32        // +0x0F0  thumbnail physical X in Multitasking View
    overview_y:          i32        // +0x0F4  thumbnail physical Y in Multitasking View
    overview_w:          i32        // +0x0F8  thumbnail physical W in Multitasking View
    overview_h:          i32        // +0x0FC  thumbnail physical H in Multitasking View
    title:               u8[48]     // +0x100
    app_id:              u8[48]     // +0x130
end
assert SurfaceSlot.SIZE == 352
assert SurfaceSlot.ALIGN == 8
assert SurfaceSlot.channel == 0x60
assert SurfaceSlot.act_vmo == 0x68
assert SurfaceSlot.pend_vmo == 0xA0
assert SurfaceSlot.title == 0x100

struct CompositorState, layout=c
    // 64-bit handles, pointers & counters
    port_h:              u64        // +0x000
    scanout_vmo:         u64        // +0x008
    scanout_va:          u64        // +0x010
    scanout_bytes:       u64        // +0x018
    scanout_backing_id:  u64        // +0x020
    wallpaper_vmo:       u64        // +0x028
    wallpaper_va:        u64        // +0x030
    wallpaper_bytes:     u64        // +0x038
    assets_va:           u64        // +0x040
    assets_bytes:        u64        // +0x048
    present_seq:         u64        // +0x050
    // 32-bit display & capability flags
    screen_w:            u32        // +0x058
    screen_h:            u32        // +0x05C
    screen_stride_bytes: u32        // +0x060
    has_input:           u32        // +0x064
    has_shell:           u32        // +0x068
    has_assets:          u32        // +0x06C
    has_serial:          u32        // +0x070
    present_in_flight:   u32        // +0x074
    retry_timer_armed:   u32        // +0x078
    // Appearance, workspaces & counters
    theme:               u32        // +0x07C
    accent:              u32        // +0x080
    scale_q16:           u32        // +0x084
    active_workspace:    u32        // +0x088
    workspace_count:     u32        // +0x08C
    overview_active:     u32        // +0x090
    has_maximized:       u32        // +0x094
    next_surface_id:     u32        // +0x098
    next_config_serial:  u32        // +0x09C
    next_z_order:        u32        // +0x0A0
    next_press_serial:   u32        // +0x0A4
    // Usable work area (logical pt)
    work_x:              i32        // +0x0A8
    work_y:              i32        // +0x0AC
    work_w:              i32        // +0x0B0
    work_h:              i32        // +0x0B4
    // Focus, pointer & grab state
    focused_slot:        i32        // +0x0B8
    hover_slot:          i32        // +0x0BC
    pointer_px_x:        i32        // +0x0C0
    pointer_px_y:        i32        // +0x0C4
    cursor_w:            u32        // +0x0C8
    cursor_h:            u32        // +0x0CC
    cursor_drawn_x:      i32        // +0x0D0
    cursor_drawn_y:      i32        // +0x0D4
    cursor_drawn_w:      u32        // +0x0D8
    cursor_drawn_h:      u32        // +0x0DC
    cursor_drawn_valid:  u32        // +0x0E0
    btn_mask:            u32        // +0x0E4
    key_mods:            u32        // +0x0E8
    grab_mode:           u32        // +0x0EC
    grab_slot:           i32        // +0x0F0
    grab_edges:          u32        // +0x0F4
    grab_serial:         u32        // +0x0F8
    grab_start_px_x:     i32        // +0x0FC
    grab_start_px_y:     i32        // +0x100
    grab_orig_x:         i32        // +0x104
    grab_orig_y:         i32        // +0x108
    grab_orig_w:         i32        // +0x10C
    grab_orig_h:         i32        // +0x110
    // Dirty tracking
    needs_compose:       u32        // +0x114
    full_repaint:        u32        // +0x118
    dirty_count:         u32        // +0x11C
    dirty_rects:         u8[MAX_DIRTY_RECTS * devt.RectU32.SIZE] // +0x120 (256 B)
end
assert CompositorState.SIZE == 0x220
assert CompositorState.ALIGN == 8

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract log_bytes
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract log_cstr
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract log_u64_dec
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract log_i64_dec
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 224
    stack_net 0
end

contract slot_ptr
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract find_slot_by_id
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract add_dirty_px
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract add_dirty_logical
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

contract mark_full_repaint
    inputs    none
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract recompute_work_area
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract send_channel_bytes
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

contract send_header
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract send_configure
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract broadcast_window_list
    inputs    none
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract unmap_and_close_vmo
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

contract cleanup_surface
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 352
    stack_net 0
end

// ============================================================================
// Global State Regions (Emitted by porygon.asm)
// ============================================================================

region rodata, align=8
    str_minus: byte "-", 0
end

region bss, nobits, align=16
    comp:          reserve u8[CompositorState.SIZE]
    surfaces:      reserve u8[MAX_SURFACES * SurfaceSlot.SIZE]
    winlist_buf:   reserve u8[proto.WindowListHeader.SIZE + proto.MAX_WINDOW_LIST * proto.WindowSummary.SIZE]
end

// ============================================================================
// Executable Helpers
// ============================================================================

region text, align=16

    // log_bytes(ptr, len) — writes bytes to HANDLE_SERIAL if available
    align 4
    log_bytes:
        do
            let ptr @ abi.s0, len @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            if a1 == 0 then
                ret
            end
            addr @t0, comp
            t0:32 = mem32[t0 + CompositorState.has_serial]
            if t0:32 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                ptr := a0
                len := a1
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, HANDLE_SERIAL
                a2 := ptr
                a3 := len
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // log_cstr(cstr_ptr)
    align 4
    log_cstr:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            if a0 == 0 then
                ret
            end
            a1 = 0
            while a1 <u 256 do
                t0 = mem8[a0 + a1]
                if t0 == 0 then
                    break
                end
                a1 += 1
            end
            if a1 == 0 then
                ret
            end
            frame save abi.lr, align 16
                invoke log_bytes
            end
            ret
        end

    // log_u64_dec(val)
    align 4
    log_u64_dec:
        do
            let v @ abi.s0, idx @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, locals(digits: u8[32]), align 16
                v := a0
                idx = 31
                if v == 0 then
                    addr_stack @t0, frame.digits
                    t1 = '0'
                    mem8[t0 + idx] = t1
                    idx -= 1
                else
                    while v ~= 0 do
                        a0 := v
                        a1 = 10
                        invoke math.divide_unsigned_64
                        // rem = v - quot * 10
                        t0 := r0
                        t1 = 10
                        t0 *= t1
                        t1 := v
                        t1 -= t0
                        t1 += '0'
                        addr_stack @t0, frame.digits
                        mem8[t0 + idx] = t1
                        idx -= 1
                        v := r0
                    end
                end
                idx += 1
                addr_stack @a0, frame.digits
                a0 += idx
                a1 = 32
                a1 -= idx
                invoke log_bytes
            end
            ret
        end

    // log_i64_dec(val)
    align 4
    log_i64_dec:
        do
            let v @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1
            frame save abi.lr, abi.s0, align 16
                v := a0
                if v <s 0 then
                    addr @a0, str_minus
                    a1 = 1
                    invoke log_bytes
                    a0 = 0
                    a0 -= v
                else
                    a0 := v
                end
                invoke log_u64_dec
            end
            ret
        end

    // slot_ptr(slot_idx) -> *SurfaceSlot
    align 4
    slot_ptr:
        do
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            r0 := a0
            movi @t0, SurfaceSlot.SIZE
            r0 *= t0
            addr @t0, surfaces
            r0 += t0
            ret
        end

    // find_slot_by_id(surface_id) -> slot_idx or SLOT_NONE (-1)
    align 4
    find_slot_by_id:
        do
            let want_id @ abi.arg0, i @ abi.arg1, ptr @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if want_id == 0 then
                r0 = SLOT_NONE
                ret
            end
            addr @ptr, surfaces
            i = 0
            while i <u MAX_SURFACES do
                t0:32 = mem32[ptr + SurfaceSlot.in_use]
                if t0:32 >=u 2 then
                    t1:32 = mem32[ptr + SurfaceSlot.surface_id]
                    if t1:32 == want_id:32 then
                        r0 := i
                        ret
                    end
                end
                ptr += SurfaceSlot.SIZE
                i += 1
            end
            r0 = SLOT_NONE
            ret
        end

    // mark_full_repaint()
    align 4
    mark_full_repaint:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, comp
            t1 = 1
            mem32[t0 + CompositorState.needs_compose] = t1:32
            mem32[t0 + CompositorState.full_repaint] = t1:32
            t1 = 0
            mem32[t0 + CompositorState.dirty_count] = t1:32
            ret
        end

    // add_dirty_px(x: i32, y: i32, w: i32, h: i32)
    // Clamps to [0..screen_w) x [0..screen_h), appends to dirty_rects or escalates to full_repaint.
    align 4
    add_dirty_px:
        do
            let rx0 @ abi.arg0, ry0 @ abi.arg1, rw @ abi.arg2, rh @ abi.arg3
            let rx1 @ abi.arg4, ry1 @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1

            // Sign-extend 32-bit inputs cleanly
            if_arch x86
                movsxd @rx0, @rx0:32
                movsxd @ry0, @ry0:32
                movsxd @rw, @rw:32
                movsxd @rh, @rh:32
            elseif_arch aarch64
                sxtw @rx0, @rx0:32
                sxtw @ry0, @ry0:32
                sxtw @rw, @rw:32
                sxtw @rh, @rh:32
            end

            if rw <=s 0 then
                ret
            end
            if rh <=s 0 then
                ret
            end

            addr @t0, comp
            t1 = 1
            mem32[t0 + CompositorState.needs_compose] = t1:32
            t1:32 = mem32[t0 + CompositorState.full_repaint]
            if t1:32 ~= 0 then
                ret
            end

            rx1 := rx0
            rx1 += rw
            ry1 := ry0
            ry1 += rh
            if rx0 <s 0 then
                rx0 = 0
            end
            if ry0 <s 0 then
                ry0 = 0
            end
            t1:32 = mem32[t0 + CompositorState.screen_w]
            if rx1 >s t1 then
                rx1 := t1
            end
            t1:32 = mem32[t0 + CompositorState.screen_h]
            if ry1 >s t1 then
                ry1 := t1
            end
            if rx1 <=s rx0 then
                ret
            end
            if ry1 <=s ry0 then
                ret
            end

            rw := rx1
            rw -= rx0
            rh := ry1
            rh -= ry0

            // If dirty_count == MAX_DIRTY_RECTS, escalate to full_repaint
            t1:32 = mem32[t0 + CompositorState.dirty_count]
            if t1 >=u MAX_DIRTY_RECTS then
                t1 = 1
                mem32[t0 + CompositorState.full_repaint] = t1:32
                t1 = 0
                mem32[t0 + CompositorState.dirty_count] = t1:32
                ret
            end

            // Append rect
            rx1 := t1
            rx1 <<= 4                        // RectU32.SIZE == 16
            rx1 += CompositorState.dirty_rects
            rx1 += t0
            mem32[rx1 + devt.RectU32.x] = rx0:32
            mem32[rx1 + devt.RectU32.y] = ry0:32
            mem32[rx1 + devt.RectU32.w] = rw:32
            mem32[rx1 + devt.RectU32.h] = rh:32
            t1 += 1
            mem32[t0 + CompositorState.dirty_count] = t1:32
            ret
        end

    // add_dirty_logical(lx: i32, ly: i32, lw: i32, lh: i32, margin_pt: i32)
    align 4
    add_dirty_logical:
        do
            let lx @ abi.s0, ly @ abi.s1, lw @ abi.s2, lh @ abi.s3, sc_q @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                if_arch x86
                    movsxd @lx, @a0:32
                    movsxd @ly, @a1:32
                    movsxd @lw, @a2:32
                    movsxd @lh, @a3:32
                    movsxd @t0, @a4:32
                elseif_arch aarch64
                    sxtw @lx, @a0:32
                    sxtw @ly, @a1:32
                    sxtw @lw, @a2:32
                    sxtw @lh, @a3:32
                    sxtw @t0, @a4:32
                end
                lx -= t0
                ly -= t0
                t0 <<= 1
                lw += t0
                lh += t0

                addr @t0, comp
                sc_q:32 = mem32[t0 + CompositorState.scale_q16]

                a0 := lx
                a1 := sc_q
                invoke math.scale_q16
                lx := r0

                a0 := ly
                a1 := sc_q
                invoke math.scale_q16
                ly := r0

                a0 := lw
                a1 := sc_q
                invoke math.scale_q16_min1
                lw := r0
                lw += 2

                a0 := lh
                a1 := sc_q
                invoke math.scale_q16_min1
                lh := r0
                lh += 2

                a0 := lx
                a1 := ly
                a2 := lw
                a3 := lh
                invoke add_dirty_px
            end
            ret
        end

    // recompute_work_area() — updates comp.work_x/y/w/h from screen size, scale_q16 & panel exclusive zones
    align 4
    recompute_work_area:
        do
            let log_w @ abi.s0, log_h @ abi.s1, top_z @ abi.s2, bot_z @ abi.s3, i @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, comp
                a0:32 = mem32[t0 + CompositorState.screen_w]
                a1:32 = mem32[t0 + CompositorState.scale_q16]
                invoke math.px_to_pt
                log_w := r0
                if log_w <s 64 then
                    log_w = 64
                end

                addr @t0, comp
                a0:32 = mem32[t0 + CompositorState.screen_h]
                a1:32 = mem32[t0 + CompositorState.scale_q16]
                invoke math.px_to_pt
                log_h := r0
                if log_h <s 64 then
                    log_h = 64
                end

                top_z = 0
                bot_z = 0
                i = 0
                while i <u MAX_SURFACES do
                    a0 := i
                    invoke slot_ptr
                    t0:32 = mem32[r0 + SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[r0 + SurfaceSlot.role]
                        if t0:32 == proto.ROLE_PANEL then
                            t0:32 = mem32[r0 + SurfaceSlot.panel_visible]
                            if t0:32 ~= 0 then
                                t0:32 = mem32[r0 + SurfaceSlot.anchor]
                                t1:32 = mem32[r0 + SurfaceSlot.exclusive_zone]
                                if t0:32 == proto.ANCHOR_TOP then
                                    if t1 >u top_z then
                                        top_z := t1
                                    end
                                elseif t0:32 == proto.ANCHOR_BOTTOM then
                                    if t1 >u bot_z then
                                        bot_z := t1
                                    end
                                end
                            end
                        end
                    end
                    i += 1
                end

                addr @t0, comp
                t1 = 0
                mem32[t0 + CompositorState.work_x] = t1:32
                mem32[t0 + CompositorState.work_y] = top_z:32
                mem32[t0 + CompositorState.work_w] = log_w:32
                t1 := log_h
                t1 -= top_z
                t1 -= bot_z
                if t1 <s 64 then
                    t1 = 64
                end
                mem32[t0 + CompositorState.work_h] = t1:32
            end
            ret
        end

    // send_channel_bytes(chan_h, bytes_ptr, bytes_len) -> err
    align 4
    send_channel_bytes:
        do
            let chan @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                r0 = err.ERR_BAD_HANDLE
                ret
            end
            frame save abi.lr, abi.s0, locals(desc: u8[ipc.ChanMsgDesc.SIZE]), align 16
                chan := a0
                addr_stack @t0, frame.desc
                mem64[t0 + ipc.ChanMsgDesc.bytes_ptr] = a1
                mem32[t0 + ipc.ChanMsgDesc.bytes_len] = a2:32
                a0 = 0
                mem64[t0 + ipc.ChanMsgDesc.handles_ptr] = a0
                mem32[t0 + ipc.ChanMsgDesc.handles_len] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.flags] = a0:32
                mem32[t0 + ipc.ChanMsgDesc.pad] = a0:32

                a0 = sc.SYS_CHAN_SEND
                a1 := chan
                addr_stack @a2, frame.desc
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := r1
            end
            ret
        end

    // send_header(chan_h, kind, serial, aux) -> err
    align 4
    send_header:
        do
            let chan @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, locals(hdr: u8[proto.Header.SIZE]), align 16
                chan := a0
                addr_stack @t0, frame.hdr
                mem16[t0 + proto.Header.kind] = a1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.Header.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.serial] = a2:32
                mem32[t0 + proto.Header.aux] = a3:32
                a0 := chan
                a1 := t0
                a2 = proto.Header.SIZE
                invoke send_channel_bytes
            end
            ret
        end

    // send_configure(slot_ptr) — computes exact native_width/height and sends EVENT_CONFIGURED
    align 4
    send_configure:
        do
            let slotp @ abi.s0, sc_q @ abi.s1, nw @ abi.s2, nh @ abi.s3, ser @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ev: u8[proto.ConfigureEvent.SIZE]), align 16
                slotp := a0
                t0 = mem64[slotp + SurfaceSlot.channel]
                if t0 == 0 then
                    goto .done
                end

                addr @t0, comp
                sc_q:32 = mem32[t0 + CompositorState.scale_q16]
                ser:32 = mem32[t0 + CompositorState.next_config_serial]
                t1 := ser
                t1 += 1
                mem32[t0 + CompositorState.next_config_serial] = t1:32
                mem32[slotp + SurfaceSlot.config_serial] = ser:32

                a0:32 = mem32[slotp + SurfaceSlot.width]
                a1 := sc_q
                invoke math.scale_q16_min1
                nw := r0

                a0:32 = mem32[slotp + SurfaceSlot.height]
                a1 := sc_q
                invoke math.scale_q16_min1
                nh := r0

                addr_stack @t0, frame.ev
                t1 = proto.EVENT_CONFIGURED
                mem16[t0 + proto.Header.kind] = t1
                t1 = 0
                mem16[t0 + proto.Header.flags] = t1
                t1 = proto.ConfigureEvent.SIZE
                mem32[t0 + proto.Header.size] = t1:32
                mem32[t0 + proto.Header.serial] = ser:32
                t1:32 = mem32[slotp + SurfaceSlot.surface_id]
                mem32[t0 + proto.Header.aux] = t1:32

                t1:32 = mem32[slotp + SurfaceSlot.width]
                mem32[t0 + proto.ConfigureEvent.width] = t1:32
                t1:32 = mem32[slotp + SurfaceSlot.height]
                mem32[t0 + proto.ConfigureEvent.height] = t1:32
                mem32[t0 + proto.ConfigureEvent.scale_q16] = sc_q:32
                mem32[t0 + proto.ConfigureEvent.native_width] = nw:32
                mem32[t0 + proto.ConfigureEvent.native_height] = nh:32

                addr @a1, comp
                t1:32 = mem32[a1 + CompositorState.theme]
                mem32[t0 + proto.ConfigureEvent.theme] = t1:32
                t1:32 = mem32[a1 + CompositorState.accent]
                mem32[t0 + proto.ConfigureEvent.accent] = t1:32

                t1:32 = mem32[slotp + SurfaceSlot.states]
                a2:32 = mem32[a1 + CompositorState.overview_active]
                if a2:32 ~= 0 then
                    t1 |= proto.STATE_OVERVIEW
                end
                mem32[t0 + proto.ConfigureEvent.states] = t1:32

                t1:32 = mem32[a1 + CompositorState.active_workspace]
                mem32[t0 + proto.ConfigureEvent.workspace] = t1:32
                t1 = 0
                mem32[t0 + proto.ConfigureEvent._reserved] = t1:32

                a0 = mem64[slotp + SurfaceSlot.channel]
                addr_stack @a1, frame.ev
                a2 = proto.ConfigureEvent.SIZE
                invoke send_channel_bytes
            .done:
            end
            ret
        end

    // broadcast_window_list() — computes has_maximized & sends SHELL_WINDOW_LIST over HANDLE_SHELL
    align 4
    broadcast_window_list:
        do
            let i @ abi.s0, wcnt @ abi.s1, has_max @ abi.s2, act_ws @ abi.s3, dst @ abi.s4, slotp @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                addr @t0, comp
                act_ws:32 = mem32[t0 + CompositorState.active_workspace]
                wcnt = 0
                has_max = 0

                addr @dst, winlist_buf
                dst += proto.WindowListHeader.SIZE

                i = 0
                while i <u MAX_SURFACES do
                    a0 := i
                    invoke slot_ptr
                    slotp := r0
                    t0:32 = mem32[slotp + SurfaceSlot.in_use]
                    if t0:32 >=u 2 then
                        t0:32 = mem32[slotp + SurfaceSlot.role]
                        if t0:32 == proto.ROLE_WINDOW then
                            // Check has_maximized on active workspace (visible & not minimized)
                            t0:32 = mem32[slotp + SurfaceSlot.workspace]
                            if t0:32 == act_ws:32 then
                                t1:32 = mem32[slotp + SurfaceSlot.states]
                                a0 := t1
                                a0 &= proto.STATE_MINIMIZED
                                if a0 == 0 then
                                    a0 := t1
                                    a0 &= proto.STATE_MAXIMIZED
                                    if a0 ~= 0 then
                                        has_max = 1
                                    end
                                end
                            end

                            if wcnt <u proto.MAX_WINDOW_LIST then
                                // Zero 80B WindowSummary
                                a0 = 0
                                t1 = 0
                                while a0 <u proto.WindowSummary.SIZE do
                                    mem64[dst + a0] = t1
                                    a0 += 8
                                end
                                t0:32 = mem32[slotp + SurfaceSlot.surface_id]
                                mem32[dst + proto.WindowSummary.surface_id] = t0:32
                                t0:32 = mem32[slotp + SurfaceSlot.workspace]
                                mem32[dst + proto.WindowSummary.workspace] = t0:32
                                t0:32 = mem32[slotp + SurfaceSlot.states]
                                mem32[dst + proto.WindowSummary.states] = t0:32

                                a1:32 = mem32[slotp + SurfaceSlot.title_len]
                                if a1 >u 31 then
                                    a1 = 31
                                end
                                mem16[dst + proto.WindowSummary.title_len] = a1
                                a2 := slotp
                                a2 += SurfaceSlot.title
                                a3 := dst
                                a3 += proto.WindowSummary.title
                                a0 = 0
                                while a0 <u a1 do
                                    t0 = mem8[a2 + a0]
                                    mem8[a3 + a0] = t0
                                    a0 += 1
                                end

                                a1:32 = mem32[slotp + SurfaceSlot.app_id_len]
                                if a1 >u 31 then
                                    a1 = 31
                                end
                                mem16[dst + proto.WindowSummary.app_id_len] = a1
                                a2 := slotp
                                a2 += SurfaceSlot.app_id
                                a3 := dst
                                a3 += proto.WindowSummary.app_id
                                a0 = 0
                                while a0 <u a1 do
                                    t0 = mem8[a2 + a0]
                                    mem8[a3 + a0] = t0
                                    a0 += 1
                                end

                                dst += proto.WindowSummary.SIZE
                                wcnt += 1
                            end
                        end
                    end
                    i += 1
                end

                addr @t0, comp
                mem32[t0 + CompositorState.has_maximized] = has_max:32
                t1:32 = mem32[t0 + CompositorState.has_shell]
                if t1:32 == 0 then
                    goto .done
                end

                // Fill WindowListHeader
                addr @dst, winlist_buf
                a2 := wcnt
                movi @t1, proto.WindowSummary.SIZE
                a2 *= t1
                a2 += proto.WindowListHeader.SIZE

                t1 = proto.SHELL_WINDOW_LIST
                mem16[dst + proto.Header.kind] = t1
                t1 = 0
                mem16[dst + proto.Header.flags] = t1
                mem32[dst + proto.Header.size] = a2:32
                mem32[dst + proto.Header.serial] = t1:32
                mem32[dst + proto.Header.aux] = wcnt:32

                mem32[dst + proto.WindowListHeader.window_count] = wcnt:32
                mem32[dst + proto.WindowListHeader.active_workspace] = act_ws:32
                t1:32 = mem32[t0 + CompositorState.workspace_count]
                mem32[dst + proto.WindowListHeader.workspace_count] = t1:32
                mem32[dst + proto.WindowListHeader.has_maximized] = has_max:32
                t1:32 = mem32[t0 + CompositorState.overview_active]
                mem32[dst + proto.WindowListHeader.overview_active] = t1:32
                t1:32 = mem32[t0 + CompositorState.theme]
                mem32[dst + proto.WindowListHeader.theme] = t1:32
                t1:32 = mem32[t0 + CompositorState.accent]
                mem32[dst + proto.WindowListHeader.accent] = t1:32
                t1:32 = mem32[t0 + CompositorState.scale_q16]
                mem32[dst + proto.WindowListHeader.scale_q16] = t1:32

                movi @a0, HANDLE_SHELL
                addr @a1, winlist_buf
                invoke send_channel_bytes
            .done:
            end
            ret
        end

    // unmap_and_close_vmo(vmo_h, va, bytes)
    align 4
    unmap_and_close_vmo:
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
                        movi @a1, HANDLE_SELF_SPACE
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

    // cleanup_surface(slot_idx) — frees active+pending VMOs, closes channel, resets slot & updates focus/work area
    align 4
    cleanup_surface:
        do
            let slot_i @ abi.s0, slotp @ abi.s1, was_open @ abi.s2, was_panel @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if a0 >=u MAX_SURFACES then
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                slot_i := a0
                invoke slot_ptr
                slotp := r0

                was_open:32 = mem32[slotp + SurfaceSlot.in_use]
                if was_open:32 == 0 then
                    goto .done
                end
                was_panel = 0
                t0:32 = mem32[slotp + SurfaceSlot.role]
                if t0:32 == proto.ROLE_PANEL then
                    was_panel = 1
                end

                // Mark old rect dirty before clearing
                if was_open:32 >=u 2 then
                    a0:32 = mem32[slotp + SurfaceSlot.x]
                    a1:32 = mem32[slotp + SurfaceSlot.y]
                    a2:32 = mem32[slotp + SurfaceSlot.width]
                    a3:32 = mem32[slotp + SurfaceSlot.height]
                    a4 = SHADOW_MARGIN_PT
                    invoke add_dirty_logical
                end

                // Unmap & close active VMO
                a0 = mem64[slotp + SurfaceSlot.act_vmo]
                a1 = mem64[slotp + SurfaceSlot.act_va]
                a2 = mem64[slotp + SurfaceSlot.act_map_bytes]
                invoke unmap_and_close_vmo

                // Unmap & close pending VMO
                a0 = mem64[slotp + SurfaceSlot.pend_vmo]
                a1 = mem64[slotp + SurfaceSlot.pend_va]
                a2 = mem64[slotp + SurfaceSlot.pend_map_bytes]
                invoke unmap_and_close_vmo

                // Close client channel
                a1 = mem64[slotp + SurfaceSlot.channel]
                if a1 ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end

                // Zero entire SurfaceSlot
                a0 = 0
                t0 = 0
                while a0 <u SurfaceSlot.SIZE do
                    mem64[slotp + a0] = t0
                    a0 += 8
                end

                // Clear dangling compositor references
                addr @t0, comp
                t1:32 = mem32[t0 + CompositorState.focused_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.focused_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.hover_slot]
                if t1:32 == slot_i:32 then
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.hover_slot] = t1:32
                end
                t1:32 = mem32[t0 + CompositorState.grab_slot]
                if t1:32 == slot_i:32 then
                    t1 = GRAB_NONE
                    mem32[t0 + CompositorState.grab_mode] = t1:32
                    t1 = SLOT_NONE
                    mem32[t0 + CompositorState.grab_slot] = t1:32
                end

                if was_panel ~= 0 then
                    invoke recompute_work_area
                end

                // Pick next highest-Z visible window on active workspace to focus if needed
                addr @t0, comp
                t1:32 = mem32[t0 + CompositorState.focused_slot]
                if_arch x86
                    movsxd @t1, @t1:32
                elseif_arch aarch64
                    sxtw @t1, @t1:32
                end
                if t1 <s 0 then
                    a0 = 0
                    a1 = SLOT_NONE      // best_slot
                    a2 = 0              // best_z
                    a3:32 = mem32[t0 + CompositorState.active_workspace]
                    while a0 <u MAX_SURFACES do
                        a4 := a0
                        movi @t1, SurfaceSlot.SIZE
                        a4 *= t1
                        addr @t1, surfaces
                        a4 += t1
                        t1:32 = mem32[a4 + SurfaceSlot.in_use]
                        if t1:32 >=u 2 then
                            t1:32 = mem32[a4 + SurfaceSlot.role]
                            if t1:32 == proto.ROLE_WINDOW then
                                t1:32 = mem32[a4 + SurfaceSlot.workspace]
                                if t1:32 == a3:32 then
                                    t1:32 = mem32[a4 + SurfaceSlot.states]
                                    t1 &= proto.STATE_MINIMIZED
                                    if t1 == 0 then
                                        t1:32 = mem32[a4 + SurfaceSlot.z_order]
                                        if t1 >=u a2 then
                                            a2 := t1
                                            a1 := a0
                                        end
                                    end
                                end
                            end
                        end
                        a0 += 1
                    end
                    if a1 >=s 0 then
                        mem32[t0 + CompositorState.focused_slot] = a1:32
                        a0 := a1
                        invoke slot_ptr
                        slotp := r0
                        t1:32 = mem32[slotp + SurfaceSlot.states]
                        t1 |= proto.STATE_FOCUSED
                        mem32[slotp + SurfaceSlot.states] = t1:32
                        a0 = mem64[slotp + SurfaceSlot.channel]
                        a1 = proto.EVENT_FOCUS
                        a2 = 0
                        a3 = 1
                        invoke send_header
                        a0 := slotp
                        invoke send_configure
                    end
                end

                invoke mark_full_repaint
                invoke broadcast_window_list
            .done:
            end
            ret
        end

end
