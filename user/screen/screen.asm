// user/screen/screen.asm — Groudon Graphical Framebuffer Terminal & Console Bridge
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, Strict W^X `GEX_KIND_USER`
//
// Pre-wired handle slots (granted by PID 1 overseer):
//   Slot 0 (H_SLOT_SELF_PROC)  : Self Process
//   Slot 1 (H_SLOT_SELF_SPACE) : Self VmSpace
//   Slot 2 (H_SLOT_SELF_JOB)   : Self Job
//   Slot 3 (H_FB_DISP)         : DEV_KIND_DISPLAY handle
//   Slot 4 (H_FB_SERIAL)       : Physical full-duplex serial ByteStream
//   Slot 5 (H_FB_SHELL_IO)     : Optional shell-side console ByteStream
//
// Full-screen 640x480 XRGB8888 (300 pages = 1,228,800 B, 80x30 8x16 cells):
//   Row 0      (y = 0..15)   : Steel-blue header bar (#1E3A5F bg, #F8FAFC fg)
//   Rows 1..28 (y = 16..463) : 80x28 scrolling console (#0F172A bg, #E2E8F0/#34D399 fg,
//                              2-px #22D3EE cyan edge bars, #38BDF8 cursor block)
//   Row 29     (y = 464..479): Deep indigo footer bar (#1E293B bg, #FACC15 gold fg)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/screen/font8x16.asm" as font

if_arch x86
    bits 64
end

export _start

// ---- Pre-Wired Handle Slots ----
H_SLOT_SELF_PROC  = (1 << 16) | 0
H_SLOT_SELF_SPACE = (1 << 16) | 1
H_SLOT_SELF_JOB   = (1 << 16) | 2
H_FB_DISP         = (1 << 16) | 3
H_FB_SERIAL       = (1 << 16) | 4
H_FB_SHELL_IO     = (1 << 16) | 5
H_FB_INPUT        = (1 << 16) | 6

// ---- Port Correlation Keys ----
KEY_SERIAL        = 1
KEY_SHELL_IO      = 2
KEY_DRAW          = 3
KEY_PRESENT       = 4
KEY_INPUT         = 5

// ---- Framebuffer & Grid Geometry ----
FB_W              = 640
FB_H              = 480
FB_STRIDE         = 2560                    // 640 * 4 bytes
FB_BYTES          = 1228800                 // 640 * 480 * 4 = 300 * 4096 B
GRID_COLS         = 80
GRID_ROWS         = 30
TERM_ROWS         = 28
TERM_CELLS        = 2240                    // 80 * 28
TERM_SCROLL_BYTES = 2160                    // 80 * 27 (multiple of 8!)
DRAW_COALESCE_NS  = 33000000                // 33 ms (~30 FPS coalesce timer)
INPUT_POLL_NS     = 16000000                // 16 ms (~60 Hz keyboard poll timer)
SH_TX_CAP         = 256
SH_TX_MASK        = 255
IN_READ_BATCH     = 8

// ---- XRGB8888 Color Palette (little-endian 0x00RRGGBB) ----
COL_HDR_BG        = 0x001E3A5F              // steel-blue header background
COL_HDR_FG        = 0x00F8FAFC              // bright white header text
COL_TERM_BG       = 0x000F172A              // dark slate console background
COL_TERM_FG       = 0x00E2E8F0              // crisp light-gray console text
COL_TERM_EMER     = 0x0034D399              // emerald accent / ANSI green
COL_TERM_CYAN     = 0x0038BDF8              // bright sky-cyan / ANSI cyan
COL_TERM_GOLD     = 0x00FACC15              // bright gold / ANSI yellow
COL_TERM_RED      = 0x00F87171              // soft coral red / ANSI red
COL_EDGE_CYAN     = 0x0022D3EE              // 2-pixel left/right cyan accent bar
COL_CURSOR_BG     = 0x0038BDF8              // cursor block highlight
COL_CURSOR_FG     = 0x000F172A              // dark text inside cursor block
COL_FTR_BG        = 0x001E293B              // deep indigo footer background
COL_FTR_FG        = 0x00FACC15              // bright gold footer text

// ---- Attribute Indices (term_attr[]) ----
ATTR_DEFAULT      = 0
ATTR_EMERALD      = 1
ATTR_CYAN         = 2
ATTR_GOLD         = 3
ATTR_RED          = 4

region rodata, alloc, align=8
    str_hdr:
        byte " Groudon 0.1                                                  Lua + AI Workspace ", 0
    str_ftr:
        byte " Ctrl-A: panes  |  help: commands  |  power off: shut down                       ", 0
    str_splash_1:
        byte "Groudon Display Ready (640x480)\n", 0
    str_splash_2:
        byte "Type 'help' for commands or 'power off' to shut down.\n\n", 0
    str_kbd_online:
        byte "[screen] keyboard ready\n", 0
    str_ptr_click:
        byte "[screen] click\n", 0

    // Classic macOS 12x19 arrow cursor sprite (0=transparent, 1=white outline, 2=black fill)
    ptr_sprite_ro:
        byte 1,0,0,0,0,0,0,0,0,0,0,0
        byte 1,1,0,0,0,0,0,0,0,0,0,0
        byte 1,2,1,0,0,0,0,0,0,0,0,0
        byte 1,2,2,1,0,0,0,0,0,0,0,0
        byte 1,2,2,2,1,0,0,0,0,0,0,0
        byte 1,2,2,2,2,1,0,0,0,0,0,0
        byte 1,2,2,2,2,2,1,0,0,0,0,0
        byte 1,2,2,2,2,2,2,1,0,0,0,0
        byte 1,2,2,2,2,2,2,2,1,0,0,0
        byte 1,2,2,2,2,2,2,2,2,1,0,0
        byte 1,2,2,2,2,2,2,2,2,2,1,0
        byte 1,2,2,2,2,2,1,1,1,1,1,1
        byte 1,2,2,1,2,2,1,0,0,0,0,0
        byte 1,2,1,0,1,2,2,1,0,0,0,0
        byte 1,1,0,0,1,2,2,1,0,0,0,0
        byte 1,0,0,0,0,1,2,2,1,0,0,0
        byte 0,0,0,0,0,1,2,2,1,0,0,0
        byte 0,0,0,0,0,0,1,1,0,0,0,0
        byte 0,0,0,0,0,0,0,0,0,0,0,0

    // USB HID Keyboard Usage Page 0x07 (0x1E..0x38, 27 entries) -> unshifted / shifted ASCII
    // 1E..27: 1..9,0 | 28..2C: Enter/Esc/BS/Tab/Spc (handled explicitly) | 2D..38: -=[]\ ;'`,./
    hid_sym_lo:
        byte '1', '2', '3', '4', '5', '6', '7', '8', '9', '0'
        byte 0x0d, 0x1b, 0x7f, 0x09, ' '
        byte '-', '=', '[', ']', 0x5c, 0, ';', 0x27, 0x60, ',', '.', '/'
    hid_sym_hi:
        byte '!', '@', '#', '$', '%', '^', '&', '*', '(', ')'
        byte 0x0d, 0x1b, 0x7f, 0x09, ' '
        byte '_', '+', '{', '}', '|', 0, ':', '"', '~', '<', '>', '?'

    emit font.rodata
end

region bss, write, nobits, align=16
    // Capability presence flags (probed BEFORE any SYS_VMOBJ_CREATE / SYS_PORT_CREATE)
    has_disp:     reserve u64
    has_serial:   reserve u64
    has_shell_io: reserve u64
    has_input:    reserve u64
    disp_ready:   reserve u64
    in_ready:     reserve u64
    in_timer_arm: reserve u64
    shell_eof:    reserve u64

    // Display & Port handles / framebuffer state
    port_h:       reserve u64
    fb_vmo_h:     reserve u64
    fb_va:        reserve u64
    backing_id:   reserve u64
    present_seq:  reserve u64
    in_flight:    reserve u64
    got_fb:       reserve u64
    got_rel:      reserve u64
    dirty:        reserve u64
    timer_armed:  reserve u64
    hdr_drawn:    reserve u64

    // Terminal state
    cur_col:      reserve u64
    cur_row:      reserve u64
    last_cur_col: reserve u64
    last_cur_row: reserve u64
    cur_attr:     reserve u64
    esc_state:    reserve u64
    csi_param:    reserve u64
    csi_has_num:  reserve u64

    // Kernel ABI structs & I/O buffers
    dev_info:     reserve u8[devt.DevInfo.SIZE]
    preq:         reserve u8[devt.PresentReq.SIZE]
    dmg_rects:    reserve u8[16 * devt.RectU32.SIZE]
    dmg_cnt:      reserve u64
    io_sq:        reserve u8[ipc.IoSubmitEntry.SIZE]
    ev_buf:       reserve u8[8 * ipc.PortEvent.SIZE]
    rx_buf:       reserve u8[256]
    in_ev_buf:    reserve u8[IN_READ_BATCH * devt.InputEvent.SIZE]
    in_snap_buf:  reserve u8[devt.InputOverflowSnapshot.SIZE]
    sh_tx_head:   reserve u64
    sh_tx_tail:   reserve u64
    sh_tx_buf:    reserve u8[SH_TX_CAP]
    sh_tx_chunk:  reserve u8[64]

    // 80x28 terminal cell grid & per-row dirty bitmap
    term_cells:   reserve u8[TERM_CELLS]
    term_attr:    reserve u8[TERM_CELLS]
    row_dirty:    reserve u8[TERM_ROWS]

    // Software pointer cursor state (save-under 12x19)
    ptr_vis:      reserve u64
    ptr_saved:    reserve u64
    ptr_x:        reserve u64
    ptr_y:        reserve u64
    ptr_old_x:    reserve u64
    ptr_old_y:    reserve u64
    ptr_save_px:  reserve u32[12 * 19]
end

region text, exec, align=16

    // probe_handle(arg0=handle) -> ret0=1 if slot occupied (OK or ERR_ACCESS), else 0
    align 4
    probe_handle:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, align 16
                a1 := a0
                a0 = sc.SYS_HANDLE_INSPECT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 = 0
                if r1 == err.OK then
                    r0 = 1
                else
                    t0 = err.ERR_ACCESS
                    if r1 == t0 then
                        r0 = 1
                    end
                end
            end
            ret
        end

    // stream_write_all(arg0=stream_h, arg1=buf_ptr, arg2=len)
    // Loops/chunks cleanly on partial writes and ERR_AGAIN so serial CI NEVER loses a single byte!
    align 4
    stream_write_all:
        do
            let sh @ abi.s0, ptr @ abi.s1, rem @ abi.s2, retries @ abi.s3, chunk @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sh = a0
                ptr = a1
                rem = a2
                retries = 0
                while rem ~= 0 do
                    chunk = rem
                    if chunk >u 256 then
                        chunk = 256
                    end
                    a0 = sc.SYS_STREAM_WRITE
                    a1 := sh
                    a2 := ptr
                    a3 := chunk
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 == err.OK then
                        if r0 == 0 then
                            break
                        end
                        ptr += r0
                        rem -= r0
                        retries = 0
                    else
                        t0 = err.ERR_AGAIN
                        if r1 == t0 then
                            retries += 1
                            movi @t0, 4096
                            if retries >u t0 then
                                break
                            end
                            a0 = sc.SYS_THREAD_YIELD
                            a1 = 0
                            a2 = 0
                            a3 = 0
                            a4 = 0
                            a5 = 0
                            invoke usys.u_syscall5
                        else
                            break
                        end
                    end
                end
            end
            ret
        end

    // attr_to_color(arg0=attr) -> ret0=XRGB8888 u32
    align 4
    attr_to_color:
        do
            let attr @ abi.arg0, r0 @ abi.ret0
            if attr == ATTR_EMERALD then
                movi @r0, COL_TERM_EMER
            elseif attr == ATTR_CYAN then
                movi @r0, COL_TERM_CYAN
            elseif attr == ATTR_GOLD then
                movi @r0, COL_TERM_GOLD
            elseif attr == ATTR_RED then
                movi @r0, COL_TERM_RED
            else
                movi @r0, COL_TERM_FG
            end
            ret
        end

    // draw_glyph(arg0=col, arg1=screen_row, arg2=ch, arg3=fg_xrgb, arg4=bg_xrgb)
    // Renders one crisp 8x16 glyph cell directly into fb_va (640x480 XRGB8888, stride=2560).
    align 4
    draw_glyph:
        do
            let dst_row @ abi.s0, glyph_p @ abi.s1, masks_p @ abi.s2, fg_c @ abi.s3, bg_c @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, gy @ abi.arg5
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                // Bounds check
                if a0 >=u GRID_COLS then
                    goto .done
                end
                if a1 >=u GRID_ROWS then
                    goto .done
                end

                // Load fb_va
                addr @t0, fb_va
                dst_row = mem64[t0]
                if dst_row == 0 then
                    goto .done
                end

                // Compute dst_row += screen_row * 40960 + col * 32
                // 40960 = (screen_row * 5) << 13
                t0 = a1
                t1 = a1
                t0 <<= 2
                t0 += t1
                t0 <<= 13
                dst_row += t0
                t0 = a0
                t0 <<= 5
                dst_row += t0

                // Clamp printable ASCII [0x20..0x7E], fallback to ' ' (0x20)
                if a2 <u font.FONT_FIRST_CHAR then
                    a2 = font.FONT_FIRST_CHAR
                elseif a2 >u font.FONT_LAST_CHAR then
                    a2 = font.FONT_FIRST_CHAR
                end
                a2 -= font.FONT_FIRST_CHAR
                a2 <<= 4                            // glyph index * 16 bytes
                addr @glyph_p, font.font8x16_glyphs
                glyph_p += a2
                addr @masks_p, font.font_bit_masks

                fg_c = a3
                bg_c = a4

                gy = 0
                while gy <u 16 do
                    a0 = mem8[glyph_p + gy]         // glyph row bitmap (MSB = x=0)
                    a1 = 0                          // gx = 0..7
                    a2 = dst_row                    // dst_px
                    while a1 <u 8 do
                        t0 = mem8[masks_p + a1]
                        t0 &= a0
                        if t0 ~= 0 then
                            mem32[a2] = fg_c:32
                        else
                            mem32[a2] = bg_c:32
                        end
                        a2 += 4
                        a1 += 1
                    end
                    movi @t0, FB_STRIDE
                    dst_row += t0
                    gy += 1
                end
            .done:
            end
            ret
        end

    // draw_bar_row(arg0=screen_row, arg1=cstr, arg2=fg_xrgb, arg3=bg_xrgb)
    // Renders an 80-column banner bar (Row 0 header or Row 29 footer), space-padded to 80 cols.
    align 4
    draw_bar_row:
        do
            let srow @ abi.s0, sptr @ abi.s1, fg_c @ abi.s2, bg_c @ abi.s3, col @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(ended: u64), align 16
                srow = a0
                sptr = a1
                fg_c = a2
                bg_c = a3
                t0 = 0
                mem64[stack + frame.ended] = t0

                col = 0
                while col <u GRID_COLS do
                    t0 = mem64[stack + frame.ended]
                    if t0 == 0 then
                        a2 = mem8[sptr + col]
                        if a2 == 0 then
                            t0 = 1
                            mem64[stack + frame.ended] = t0
                            a2 = ' '
                        end
                    else
                        a2 = ' '
                    end
                    a0 := col
                    a1 := srow
                    a3 := fg_c
                    a4 := bg_c
                    invoke draw_glyph
                    col += 1
                end
            end
            ret
        end

    // draw_edge_accents(arg0=screen_row)
    // Paints a crisp 2-pixel cyan accent bar (#22D3EE) on left (x=0..1) and right (x=638..639)
    // edges of console rows 1..28 (preserving foreground pixels at x=1/x=638 if any).
    align 4
    draw_edge_accents:
        do
            let row_va @ abi.s0, y @ abi.s1, cyan @ abi.s2, bg_c @ abi.s3
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, fb_va
                row_va = mem64[t0]
                if row_va == 0 then
                    goto .done
                end
                // row_va += screen_row * 40960
                t0 = a0
                t1 = a0
                t0 <<= 2
                t0 += t1
                t0 <<= 13
                row_va += t0

                movi @cyan, COL_EDGE_CYAN
                movi @bg_c, COL_TERM_BG

                y = 0
                while y <u 16 do
                    // Left edge: x=0 solid cyan; x=1 cyan if still background
                    mem32[row_va + 0] = cyan:32
                    t0:32 = mem32[row_va + 4]
                    if t0:32 == bg_c:32 then
                        mem32[row_va + 4] = cyan:32
                    end
                    // Right edge: x=638 (off 2552) cyan if background; x=639 (off 2556) solid cyan
                    movi @t1, 2552
                    t0:32 = mem32[row_va + t1]
                    if t0:32 == bg_c:32 then
                        mem32[row_va + t1] = cyan:32
                    end
                    movi @t1, 2556
                    mem32[row_va + t1] = cyan:32

                    movi @t0, FB_STRIDE
                    row_va += t0
                    y += 1
                end
            .done:
            end
            ret
        end

    // render_term_row(arg0=term_row)
    // Renders all 80 cells of console row term_row (0..27 -> screen row term_row+1) + cursor + cyan edges.
    align 4
    render_term_row:
        do
            let trow @ abi.s0, col @ abi.s1, base_idx @ abi.s2, c_row @ abi.s3, c_col @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                trow = a0
                // base_idx = trow * 80 = (trow << 6) + (trow << 4)
                base_idx = trow
                base_idx <<= 4
                t0 = base_idx
                base_idx <<= 2
                base_idx += t0

                addr @t0, cur_row
                c_row = mem64[t0]
                addr @t0, cur_col
                c_col = mem64[t0]

                col = 0
                while col <u GRID_COLS do
                    t0 = base_idx
                    t0 += col
                    addr @t1, term_attr
                    a0 = mem8[t1 + t0]

                    // Cursor block highlight at (cur_row, cur_col)
                    if trow == c_row then
                        if col == c_col then
                            movi @a3, COL_CURSOR_FG
                            movi @a4, COL_CURSOR_BG
                            goto .draw_it
                        end
                    end

                    invoke attr_to_color
                    a3 := r0
                    movi @a4, COL_TERM_BG

                .draw_it:
                    t0 = base_idx
                    t0 += col
                    addr @t1, term_cells
                    a2 = mem8[t1 + t0]
                    a0 := col
                    a1 := trow
                    a1 += 1                         // console row 0 -> screen row 1 (y=16)
                    invoke draw_glyph
                    col += 1
                end

                // Paint 2-px cyan edge bars along screen row trow + 1
                a0 := trow
                a0 += 1
                invoke draw_edge_accents
            end
            ret
        end

    // add_damage_rect(arg0=x, arg1=y, arg2=w, arg3=h) — appends clipped rect to dmg_rects (if room < 16)
    align 4
    add_damage_rect:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, dmg_cnt
            t1 = mem64[t0]
            if t1 >=u 16 then
                ret
            end
            t1 <<= 4
            addr @t0, dmg_rects
            t0 += t1
            mem32[t0 + devt.RectU32.x] = a0:32
            mem32[t0 + devt.RectU32.y] = a1:32
            mem32[t0 + devt.RectU32.w] = a2:32
            mem32[t0 + devt.RectU32.h] = a3:32
            addr @t0, dmg_cnt
            t1 = mem64[t0]
            t1 += 1
            mem64[t0] = t1
            ret
        end

    // cursor_restore() — restores save-under pixels at (ptr_old_x, ptr_old_y) and marks 12x19 damaged
    align 4
    cursor_restore:
        do
            let px @ abi.s0, py @ abi.s1, row @ abi.s2, col @ abi.s3, fb @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, ptr_saved
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                t1 = 0
                mem64[t0] = t1
                addr @t0, fb_va
                fb = mem64[t0]
                if fb == 0 then
                    goto .done
                end
                addr @t0, ptr_old_x
                px = mem64[t0]
                addr @t0, ptr_old_y
                py = mem64[t0]
                row = 0
                while row <u 19 do
                    a0 = py
                    a0 += row
                    if a0 >=u FB_H then
                        break
                    end
                    movi @t0, FB_STRIDE
                    a0 *= t0
                    a0 += fb
                    col = 0
                    while col <u 12 do
                        a1 = px
                        a1 += col
                        if a1 >=u FB_W then
                            break
                        end
                        a2 = row
                        t0 = 12
                        a2 *= t0
                        a2 += col
                        addr @t0, ptr_save_px
                        t1:32 = mem32[t0 + a2 * 4]
                        mem32[a0 + a1 * 4] = t1:32
                        col += 1
                    end
                    row += 1
                end
                a0 := px
                a1 := py
                a2 = 12
                a3 = 19
                invoke add_damage_rect
            .done:
            end
            ret
        end

    // cursor_paint() — saves pixels under (ptr_x, ptr_y), draws 12x19 arrow sprite, marks 12x19 damaged
    align 4
    cursor_paint:
        do
            let px @ abi.s0, py @ abi.s1, row @ abi.s2, col @ abi.s3, fb @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                addr @t0, ptr_vis
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, fb_va
                fb = mem64[t0]
                if fb == 0 then
                    goto .done
                end
                addr @t0, ptr_x
                px = mem64[t0]
                addr @t0, ptr_y
                py = mem64[t0]
                addr @t0, ptr_old_x
                mem64[t0] = px
                addr @t0, ptr_old_y
                mem64[t0] = py
                addr @t0, ptr_saved
                t1 = 1
                mem64[t0] = t1
                row = 0
                while row <u 19 do
                    a0 = py
                    a0 += row
                    if a0 >=u FB_H then
                        break
                    end
                    movi @t0, FB_STRIDE
                    a0 *= t0
                    a0 += fb
                    col = 0
                    while col <u 12 do
                        a1 = px
                        a1 += col
                        if a1 >=u FB_W then
                            break
                        end
                        a2 = row
                        t0 = 12
                        a2 *= t0
                        a2 += col
                        t1:32 = mem32[a0 + a1 * 4]
                        addr @t0, ptr_save_px
                        mem32[t0 + a2 * 4] = t1:32
                        addr @t0, ptr_sprite_ro
                        t0 = mem8[t0 + a2]
                        if t0 == 1 then
                            movi @t1, 0x00FFFFFF
                            mem32[a0 + a1 * 4] = t1:32
                        elseif t0 == 2 then
                            t1 = 0x00000000
                            mem32[a0 + a1 * 4] = t1:32
                        end
                        col += 1
                    end
                    row += 1
                end
                a0 := px
                a1 := py
                a2 = 12
                a3 = 19
                invoke add_damage_rect
            .done:
            end
            ret
        end

    // render_fb() — Renders header/footer (if needed) and all dirty console rows into fb_va.
    align 4
    render_fb:
        do
            let r @ abi.s0, lc_row @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, disp_ready
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

                // Reset damage rect list (full frame when hdr_drawn == 0, else exact dirty row spans + cursor!)
                addr @t0, dmg_cnt
                t1 = 0
                mem64[t0] = t1

                // Restore previous cursor save-under before updating any cells!
                invoke cursor_restore

                // Draw Row 0 header bar and Row 29 bottom status bar (page #290+!)
                addr @t0, hdr_drawn
                t1 = mem64[t0]
                if t1 == 0 then
                    a0 = 0
                    addr @a1, str_hdr
                    movi @a2, COL_HDR_FG
                    movi @a3, COL_HDR_BG
                    invoke draw_bar_row

                    a0 = 29
                    addr @a1, str_ftr
                    movi @a2, COL_FTR_FG
                    movi @a3, COL_FTR_BG
                    invoke draw_bar_row

                    addr @t0, hdr_drawn
                    t1 = 1
                    mem64[t0] = t1
                    addr @t0, dmg_cnt
                    t1 = 99                             // sentinel: force full-frame present on first frame
                    mem64[t0] = t1
                end

                // Mark old and new cursor rows dirty so cursor block always stays sharp
                addr @t0, last_cur_row
                lc_row = mem64[t0]
                if lc_row <u TERM_ROWS then
                    addr @t0, row_dirty
                    t1 = 1
                    mem8[t0 + lc_row] = t1
                end
                addr @t0, cur_row
                t1 = mem64[t0]
                if t1 <u TERM_ROWS then
                    addr @t0, row_dirty
                    a0 = 1
                    mem8[t0 + t1] = a0
                end
                addr @t0, last_cur_row
                mem64[t0] = t1
                addr @t0, cur_col
                t1 = mem64[t0]
                addr @t0, last_cur_col
                mem64[t0] = t1

                // Re-render every dirty console row 0..27 and coalesce contiguous rows into damage rects
                r = 0
                while r <u TERM_ROWS do
                    addr @t0, row_dirty
                    t1 = mem8[t0 + r]
                    if t1 ~= 0 then
                        t1 = 0
                        mem8[t0 + r] = t1
                        a0 := r
                        invoke render_term_row
                        // Record row band y=(r+1)*16, h=16 into dmg_rects (merge contiguous rows!)
                        addr @t0, dmg_cnt
                        t1 = mem64[t0]
                        if t1 <u 16 then
                            a1 = r
                            a1 += 1
                            a1 <<= 4                    // ry = (r + 1) * 16
                            if t1 >u 0 then
                                a2 = t1
                                a2 -= 1
                                a2 <<= 4
                                addr @a3, dmg_rects
                                a2 += a3
                                a0:32 = mem32[a2 + devt.RectU32.y]
                                a3:32 = mem32[a2 + devt.RectU32.h]
                                a0 += a3
                                if a0 == a1 then
                                    a3 += 16
                                    mem32[a2 + devt.RectU32.h] = a3:32
                                    goto .dmg_recorded
                                end
                            end
                            a2 = t1
                            a2 <<= 4
                            addr @a3, dmg_rects
                            a2 += a3
                            a0 = 0
                            mem32[a2 + devt.RectU32.x] = a0:32
                            mem32[a2 + devt.RectU32.y] = a1:32
                            movi @a0, FB_W
                            mem32[a2 + devt.RectU32.w] = a0:32
                            a0 = 16
                            mem32[a2 + devt.RectU32.h] = a0:32
                            t1 += 1
                            mem64[t0] = t1
                        .dmg_recorded:
                        end
                    end
                    r += 1
                end
                // Paint software pointer cursor on top of updated framebuffer
                invoke cursor_paint
                addr @t0, dmg_cnt
                t1 = mem64[t0]
                if t1 >u 16 then
                    t1 = 0                              // sentinel -> legacy full-frame present
                    mem64[t0] = t1
                end
            .done:
            end
            ret
        end

    // fb_term_clear() — Clears all 80x28 cells to spaces and marks every row dirty.
    align 4
    fb_term_clear:
        do
            let i @ abi.t0, fval @ abi.t1, p @ abi.arg0, z @ abi.arg1
            addr @p, term_cells
            fval = ' '
            i = 0
            movi @z, TERM_CELLS
            while i <u z do
                mem8[p + i] = fval
                i += 1
            end
            addr @p, term_attr
            fval = 0
            i = 0
            while i <u z do
                mem8[p + i] = fval
                i += 1
            end
            addr @p, row_dirty
            fval = 1
            i = 0
            while i <u TERM_ROWS do
                mem8[p + i] = fval
                i += 1
            end
            addr @p, cur_col
            fval = 0
            mem64[p] = fval
            addr @p, cur_row
            mem64[p] = fval
            ret
        end

    // fb_term_scroll() — Scrolls 80x28 console up by 1 row and clears bottom row 27.
    align 4
    fb_term_scroll:
        do
            let i @ abi.arg0, lim @ abi.arg1, p @ abi.arg2, q @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            // Shift term_cells[80..2239] -> term_cells[0..2159] (2160 bytes = 270 qwords)
            addr @p, term_cells
            q = p
            q += GRID_COLS
            movi @lim, TERM_SCROLL_BYTES
            i = 0
            while i <u lim do
                t0 = mem64[q + i]
                mem64[p + i] = t0
                i += 8
            end
            // Clear row 27 cells to ' '
            t0 = ' '
            movi @lim, TERM_CELLS
            while i <u lim do
                mem8[p + i] = t0
                i += 1
            end

            // Shift term_attr[80..2239] -> term_attr[0..2159]
            addr @p, term_attr
            q = p
            q += GRID_COLS
            movi @lim, TERM_SCROLL_BYTES
            i = 0
            while i <u lim do
                t0 = mem64[q + i]
                mem64[p + i] = t0
                i += 8
            end
            t0 = 0
            movi @lim, TERM_CELLS
            while i <u lim do
                mem8[p + i] = t0
                i += 1
            end

            // Mark all 28 rows dirty
            addr @p, row_dirty
            t0 = 1
            i = 0
            while i <u TERM_ROWS do
                mem8[p + i] = t0
                i += 1
            end

            addr @p, cur_row
            t0 = TERM_ROWS - 1
            mem64[p] = t0
            ret
        end

    // fb_term_newline() — Advances cur_row (scrolling if needed) and resets cur_col = 0.
    align 4
    fb_term_newline:
        do
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, cur_col
                t1 = 0
                mem64[t0] = t1
                addr @t0, cur_row
                t1 = mem64[t0]
                t1 += 1
                if t1 >=u TERM_ROWS then
                    invoke fb_term_scroll
                else
                    mem64[t0] = t1
                end
            end
            ret
        end

    // fb_term_clear_eol() — Clears from cur_col..79 on cur_row to spaces.
    align 4
    fb_term_clear_eol:
        do
            let row @ abi.arg0, col @ abi.arg1, idx @ abi.arg2, p @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            addr @t0, cur_row
            row = mem64[t0]
            if row >=u TERM_ROWS then
                ret
            end
            addr @t0, cur_col
            col = mem64[t0]
            idx = row
            idx <<= 4
            t0 = idx
            idx <<= 2
            idx += t0
            addr @p, term_cells
            addr @t1, term_attr
            while col <u GRID_COLS do
                t0 = idx
                t0 += col
                row = ' '
                mem8[p + t0] = row
                row = 0
                mem8[t1 + t0] = row
                col += 1
            end
            addr @t0, cur_row
            row = mem64[t0]
            addr @p, row_dirty
            t0 = 1
            mem8[p + row] = t0
            ret
        end

    // fb_term_put_byte(arg0=cbyte)
    // Processes printable ASCII 0x20..0x7E, \n, \r, \b, \t, and skips/handles ANSI CSI/OSC sequences.
    align 4
    fb_term_put_byte:
        do
            let cbyte @ abi.s0, st @ abi.s1, r @ abi.s2, c @ abi.s3
            let a0 @ abi.arg0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                cbyte = a0
                cbyte &= 0xFF
                addr @t0, esc_state
                st = mem64[t0]

                // ---- ESC State Machine ----
                if st == 1 then
                    // Saw ESC (0x1B)
                    if cbyte == '[' then
                        t1 = 2
                        mem64[t0] = t1
                        addr @t0, csi_param
                        t1 = 0
                        mem64[t0] = t1
                        addr @t0, csi_has_num
                        mem64[t0] = t1
                    elseif cbyte == ']' then
                        t1 = 3
                        mem64[t0] = t1
                    elseif cbyte == '(' then
                        t1 = 4
                        mem64[t0] = t1
                    elseif cbyte == ')' then
                        t1 = 4
                        mem64[t0] = t1
                    else
                        t1 = 0
                        mem64[t0] = t1
                    end
                    goto .done
                elseif st == 2 then
                    // Inside ANSI CSI: ESC [ params final
                    if cbyte >=u '0' then
                        if cbyte <=u '9' then
                            addr @t0, csi_param
                            t1 = mem64[t0]
                            // t1 = t1 * 10 + (cbyte - '0')
                            r = t1
                            r <<= 3
                            t1 <<= 1
                            r += t1
                            t1 = cbyte
                            t1 -= '0'
                            r += t1
                            mem64[t0] = r
                            addr @t0, csi_has_num
                            t1 = 1
                            mem64[t0] = t1
                            goto .done
                        end
                    end
                    if cbyte == ';' then
                        // Multi-parameter SGR (e.g., 1;32m): reset param for next value
                        addr @t0, csi_param
                        t1 = 0
                        mem64[t0] = t1
                        goto .done
                    end
                    if cbyte == '?' then
                        goto .done
                    elseif cbyte == '>' then
                        goto .done
                    elseif cbyte == '<' then
                        goto .done
                    elseif cbyte == '=' then
                        goto .done
                    elseif cbyte == ' ' then
                        goto .done
                    end
                    // CSI final byte [0x40..0x7E]
                    if cbyte >=u 0x40 then
                        if cbyte <=u 0x7E then
                            addr @t0, csi_param
                            r = mem64[t0]
                            if cbyte == 'm' then
                                // SGR color handling
                                t1 = ATTR_DEFAULT
                                if r == 32 then
                                    t1 = ATTR_EMERALD
                                elseif r == 92 then
                                    t1 = ATTR_EMERALD
                                elseif r == 36 then
                                    t1 = ATTR_CYAN
                                elseif r == 96 then
                                    t1 = ATTR_CYAN
                                elseif r == 34 then
                                    t1 = ATTR_CYAN
                                elseif r == 94 then
                                    t1 = ATTR_CYAN
                                elseif r == 33 then
                                    t1 = ATTR_GOLD
                                elseif r == 93 then
                                    t1 = ATTR_GOLD
                                elseif r == 31 then
                                    t1 = ATTR_RED
                                elseif r == 91 then
                                    t1 = ATTR_RED
                                end
                                addr @t0, cur_attr
                                mem64[t0] = t1
                            elseif cbyte == 'J' then
                                if r == 2 then
                                    invoke fb_term_clear
                                end
                            elseif cbyte == 'H' then
                                addr @t0, csi_has_num
                                t1 = mem64[t0]
                                if t1 == 0 then
                                    addr @t0, cur_col
                                    mem64[t0] = t1
                                    addr @t0, cur_row
                                    mem64[t0] = t1
                                end
                            elseif cbyte == 'K' then
                                invoke fb_term_clear_eol
                            end
                        end
                    end
                    addr @t0, esc_state
                    t1 = 0
                    mem64[t0] = t1
                    goto .done
                elseif st == 3 then
                    // OSC sequence: skip until BEL (0x07) or ESC (0x1B)
                    if cbyte == 0x07 then
                        t1 = 0
                        mem64[t0] = t1
                    elseif cbyte == 0x1B then
                        t1 = 0
                        mem64[t0] = t1
                    end
                    goto .done
                elseif st == 4 then
                    // Charset 1-byte skip
                    t1 = 0
                    mem64[t0] = t1
                    goto .done
                end

                // ---- Normal State (st == 0) ----
                if cbyte == 0x1B then
                    t1 = 1
                    mem64[t0] = t1
                    goto .done
                elseif cbyte == 0x0A then
                    // LF '\n'
                    invoke fb_term_newline
                    goto .done
                elseif cbyte == 0x0D then
                    // CR '\r'
                    addr @t0, cur_col
                    t1 = 0
                    mem64[t0] = t1
                    goto .done
                elseif cbyte == 0x08 then
                    // BS '\b'
                    addr @t0, cur_col
                    c = mem64[t0]
                    if c >u 0 then
                        c -= 1
                        mem64[t0] = c
                    end
                    goto .done
                elseif cbyte == 0x7F then
                    // DEL
                    addr @t0, cur_col
                    c = mem64[t0]
                    if c >u 0 then
                        c -= 1
                        mem64[t0] = c
                    end
                    goto .done
                elseif cbyte == 0x09 then
                    // TAB '\t' -> advance to next 8-column stop
                    addr @t0, cur_col
                    c = mem64[t0]
                    c += 8
                    c &= -8
                    if c >=u GRID_COLS then
                        invoke fb_term_newline
                    else
                        mem64[t0] = c
                    end
                    goto .done
                end

                // Printable ASCII [0x20..0x7E]
                if cbyte >=u font.FONT_FIRST_CHAR then
                    if cbyte <=u font.FONT_LAST_CHAR then
                        addr @t0, cur_row
                        r = mem64[t0]
                        if r >=u TERM_ROWS then
                            invoke fb_term_scroll
                            addr @t0, cur_row
                            r = mem64[t0]
                        end
                        addr @t0, cur_col
                        c = mem64[t0]
                        if c >=u GRID_COLS then
                            invoke fb_term_newline
                            addr @t0, cur_row
                            r = mem64[t0]
                            addr @t0, cur_col
                            c = mem64[t0]
                        end

                        // idx = r * 80 + c
                        t0 = r
                        t0 <<= 4
                        t1 = t0
                        t0 <<= 2
                        t0 += t1
                        t0 += c

                        addr @t1, term_cells
                        mem8[t1 + t0] = cbyte

                        addr @a0, cur_attr
                        a0 = mem64[a0]
                        addr @t1, term_attr
                        mem8[t1 + t0] = a0

                        addr @t1, row_dirty
                        a0 = 1
                        mem8[t1 + r] = a0

                        c += 1
                        if c >=u GRID_COLS then
                            invoke fb_term_newline
                        else
                            addr @t0, cur_col
                            mem64[t0] = c
                        end
                    end
                end
            .done:
            end
            ret
        end

    // fb_term_put_cstr(arg0=cstr, arg1=attr)
    // Writes a NUL-terminated string into the terminal cell buffer with the given attribute.
    align 4
    fb_term_put_cstr:
        do
            let sptr @ abi.s0, idx @ abi.s1, prev_attr @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                sptr = a0
                addr @t0, cur_attr
                prev_attr = mem64[t0]
                mem64[t0] = a1
                idx = 0
                while idx <u 1024 do
                    a0 = mem8[sptr + idx]
                    if a0 == 0 then
                        break
                    end
                    invoke fb_term_put_byte
                    idx += 1
                end
                addr @t0, cur_attr
                mem64[t0] = prev_attr
            end
            ret
        end

    // arm_draw_timer() — Arms a single coalesced 33 ms timer (KEY_DRAW = 3) if not already armed.
    align 4
    arm_draw_timer:
        do
            let deadline @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, disp_ready
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, timer_armed
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end

                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                deadline = r0
                movi @t1, DRAW_COALESCE_NS
                deadline += t1

                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a2 := deadline
                a3 = KEY_DRAW
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, timer_armed
                    t1 = 1
                    mem64[t0] = t1
                end
            .done:
            end
            ret
        end

    // try_present_now() — Honest 2-credit PresentEndpoint submission!
    // Only renders & submits IO_OP_PRESENT when disp_ready != 0 && in_flight == 0 && dirty != 0.
    // On ERR_AGAIN, keeps dirty=1 and arms the 33 ms coalesce timer.
    align 4
    try_present_now:
        do
            let seq @ abi.s0, bid @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, disp_ready
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, in_flight
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end
                addr @t0, dirty
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

                // 1. Render dirty cells + header/footer + cursor into fb_va
                invoke render_fb

                // 2. Advance monotonic present_id
                addr @t0, present_seq
                seq = mem64[t0]
                seq += 1
                mem64[t0] = seq

                addr @t0, backing_id
                bid = mem64[t0]

                // 3. Zero & fill 64B PresentReq
                addr @t0, preq
                t1 = 0
                a0 = 0
                while a0 <u devt.PresentReq.SIZE do
                    mem64[t0 + a0] = t1
                    a0 += 8
                end
                mem64[t0 + devt.PresentReq.backing_id] = bid
                movi @t1, FB_W
                mem32[t0 + devt.PresentReq.width] = t1:32
                movi @t1, FB_H
                mem32[t0 + devt.PresentReq.height] = t1:32
                movi @t1, FB_STRIDE
                mem32[t0 + devt.PresentReq.stride_bytes] = t1:32
                t1 = devt.FMT_XRGB8888
                mem16[t0 + devt.PresentReq.format] = t1
                mem64[t0 + devt.PresentReq.present_id] = seq
                addr @a0, dmg_cnt
                t1 = mem64[a0]
                if t1 ~= 0 then
                    addr @a1, dmg_rects
                    mem64[t0 + devt.PresentReq.damage_ptr] = a1
                    mem32[t0 + devt.PresentReq.damage_count] = t1:32
                end

                // 4. Fill 64B IoSubmitEntry for IO_OP_PRESENT (buf_off = &preq)
                addr @t0, io_sq
                t1 = KEY_PRESENT
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, H_FB_DISP
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_PRESENT
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                addr @t1, preq
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                t1 = devt.PresentReq.SIZE
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                mem64[t0 + ipc.IoSubmitEntry.req_id] = seq

                // 5. Submit IO_OP_PRESENT (reserves 2 CQ credits upfront: FB + BUF_RELEASE!)
                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t0, port_h
                a1 = mem64[t0]
                addr @a2, io_sq
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    if r0 == 1 then
                        addr @t0, in_flight
                        t1 = 1
                        mem64[t0] = t1
                        addr @t0, got_fb
                        t1 = 0
                        mem64[t0] = t1
                        addr @t0, got_rel
                        mem64[t0] = t1
                        addr @t0, dirty
                        mem64[t0] = t1
                        goto .done
                    end
                end

                // ERR_AGAIN or transient failure: keep dirty=1 and retry via 33 ms timer!
                addr @t0, dirty
                t1 = 1
                mem64[t0] = t1
                invoke arm_draw_timer
            .done:
            end
            ret
        end

    // sh_tx_enqueue(arg0=buf, arg1=len) — Atomic all-or-nothing enqueue into 256B sh_tx_buf
    // Ensures multi-byte VT100 escape sequences are NEVER torn on backpressure!
    align 4
    sh_tx_enqueue:
        do
            let src @ abi.arg0, len @ abi.arg1, head @ abi.arg2, tail @ abi.arg3
            let t0 @ abi.t0, t1 @ abi.t1
            if len == 0 then
                ret
            end
            addr @t0, sh_tx_head
            head = mem64[t0]
            addr @t0, sh_tx_tail
            tail = mem64[t0]
            t0 = head
            t0 -= tail
            t0 &= SH_TX_MASK
            t1 = SH_TX_CAP - 1
            t1 -= t0                                // free bytes
            if len >u t1 then
                ret                                 // drop whole sequence rather than tearing
            end
            t0 = 0
            while t0 <u len do
                t1 = mem8[src + t0]
                addr @tail, sh_tx_buf
                mem8[tail + head] = t1
                head += 1
                head &= SH_TX_MASK
                t0 += 1
            end
            addr @t0, sh_tx_head
            mem64[t0] = head
            ret
        end

    // flush_shell_tx() — Non-blocking drain of sh_tx_buf into H_FB_SHELL_IO (stops cleanly on ERR_AGAIN!)
    align 4
    flush_shell_tx:
        do
            let head @ abi.s0, tail @ abi.s1, chunk @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                addr @t0, has_shell_io
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
            .loop:
                addr @t0, sh_tx_head
                head = mem64[t0]
                addr @t0, sh_tx_tail
                tail = mem64[t0]
                if tail == head then
                    goto .done
                end
                // Copy up to 64 contiguous ring bytes into sh_tx_chunk
                chunk = 0
                while chunk <u 64 do
                    if tail == head then
                        break
                    end
                    addr @t0, sh_tx_buf
                    t1 = mem8[t0 + tail]
                    addr @t0, sh_tx_chunk
                    mem8[t0 + chunk] = t1
                    tail += 1
                    tail &= SH_TX_MASK
                    chunk += 1
                end
                a0 = sc.SYS_STREAM_WRITE
                movi @a1, H_FB_SHELL_IO
                addr @a2, sh_tx_chunk
                a3 := chunk
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done                      // keep tail unchanged on ERR_AGAIN / error!
                end
                if r0 == 0 then
                    goto .done
                end
                // Advance real tail strictly by bytes written (r0)
                addr @t0, sh_tx_tail
                t1 = mem64[t0]
                t1 += r0
                t1 &= SH_TX_MASK
                mem64[t0] = t1
                if r0 == chunk then
                    goto .loop
                end
            .done:
            end
            ret
        end

    // arm_input_timer() — Arms 16 ms keyboard poll timer (KEY_INPUT=5) if in_ready != 0 & not armed.
    align 4
    arm_input_timer:
        do
            let deadline @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                addr @t0, in_ready
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                addr @t0, in_timer_arm
                t1 = mem64[t0]
                if t1 ~= 0 then
                    goto .done
                end
                a0 = sc.SYS_CLOCK_MONOTONIC
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                deadline = r0
                movi @t1, INPUT_POLL_NS
                deadline += t1

                a0 = sc.SYS_PORT_TIMER
                addr @t0, port_h
                a1 = mem64[t0]
                a2 := deadline
                a3 = KEY_INPUT
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 == err.OK then
                    addr @t0, in_timer_arm
                    t1 = 1
                    mem64[t0] = t1
                end
            .done:
            end
            ret
        end

    // setup_input() — Acquires canonical seat DEV_KIND_INPUT lease on Slot 6 (if granted).
    align 4
    setup_input:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, in_ready
                t1 = 0
                mem64[t0] = t1
                addr @t0, has_input
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                movi @a1, H_FB_INPUT
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, in_ready
                t1 = 1
                mem64[t0] = t1
                addr @t0, has_serial
                t1 = mem64[t0]
                if t1 ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, str_kbd_online
                    a2 = 24                         // "[screen] keyboard ready\n"
                    invoke stream_write_all
                end
            .done:
            end
            ret
        end

    // translate_hid_key(arg0=hid_usage, arg1=mods) — Translates USB HID key press/repeat to ASCII or VT100!
    align 4
    translate_hid_key:
        do
            let hid @ abi.s0, mods @ abi.s1, shift @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(seq: u8[8]), align 16
                hid = a0
                mods = a1
                shift = mods
                shift &= devt.MOD_SHIFT

                // 1. Letters A..Z (HID 0x04..0x1D)
                if hid >=u 0x04 then
                    if hid <=u 0x1d then
                        t0 = mods
                        t0 &= devt.MOD_CTRL
                        if t0 ~= 0 then
                            // Ctrl+A..Z -> 0x01..0x1A
                            t1 = hid
                            t1 -= 0x03
                            addr_stack @a0, frame.seq
                            mem8[a0] = t1
                            a1 = 1
                            invoke sh_tx_enqueue
                            goto .done
                        end
                        // Shift XOR CapsLock selects uppercase!
                        t0 = mods
                        t0 &= devt.MOD_CAPS
                        t1 = 0
                        if shift ~= 0 then
                            t1 += 1
                        end
                        if t0 ~= 0 then
                            t1 += 1
                        end
                        t1 &= 1
                        if t1 ~= 0 then
                            t1 = 'A'
                        else
                            t1 = 'a'
                        end
                        t0 = hid
                        t0 -= 0x04
                        t1 += t0
                        addr_stack @a0, frame.seq
                        mem8[a0] = t1
                        a1 = 1
                        invoke sh_tx_enqueue
                        goto .done
                    end
                end

                // 2. Digits, Enter, Esc, Backspace, Tab, Space, Symbols (HID 0x1E..0x38)
                if hid >=u 0x1e then
                    if hid <=u 0x38 then
                        // Ctrl+[ = ESC, Ctrl+\ = 0x1C, Ctrl+] = 0x1D, Ctrl+- = 0x1F
                        t0 = mods
                        t0 &= devt.MOD_CTRL
                        if t0 ~= 0 then
                            t1 = 0
                            if hid == 0x2f then
                                t1 = 0x1b
                            elseif hid == 0x31 then
                                t1 = 0x1c
                            elseif hid == 0x30 then
                                t1 = 0x1d
                            elseif hid == 0x2d then
                                t1 = 0x1f
                            end
                            if t1 ~= 0 then
                                addr_stack @a0, frame.seq
                                mem8[a0] = t1
                                a1 = 1
                                invoke sh_tx_enqueue
                                goto .done
                            end
                        end
                        t0 = hid
                        t0 -= 0x1e
                        if shift ~= 0 then
                            addr @t1, hid_sym_hi
                        else
                            addr @t1, hid_sym_lo
                        end
                        t1 = mem8[t1 + t0]
                        if t1 ~= 0 then
                            addr_stack @a0, frame.seq
                            mem8[a0] = t1
                            a1 = 1
                            invoke sh_tx_enqueue
                        end
                        goto .done
                    end
                end

                // 3. Keypad (0x54..0x63)
                if hid == 0x58 then
                    t1 = 0x0d                           // KP_ENTER -> CR
                    addr_stack @a0, frame.seq
                    mem8[a0] = t1
                    a1 = 1
                    invoke sh_tx_enqueue
                    goto .done
                elseif hid >=u 0x59 then
                    if hid <=u 0x62 then
                        // KP 1..9 -> '1'..'9', KP 0 (0x62) -> '0'
                        if hid == 0x62 then
                            t1 = '0'
                        else
                            t1 = hid
                            t1 -= 0x59
                            t1 += '1'
                        end
                        addr_stack @a0, frame.seq
                        mem8[a0] = t1
                        a1 = 1
                        invoke sh_tx_enqueue
                        goto .done
                    elseif hid == 0x63 then
                        t1 = '.'
                        addr_stack @a0, frame.seq
                        mem8[a0] = t1
                        a1 = 1
                        invoke sh_tx_enqueue
                        goto .done
                    end
                end

                // 4. Navigation / Arrows -> VT100 CSI sequences (emitted atomically!)
                addr_stack @a0, frame.seq
                t0 = 0x1b
                mem8[a0 + 0] = t0
                t0 = '['
                mem8[a0 + 1] = t0
                if hid == 0x52 then                     // UP -> ESC[A
                    t0 = 'A'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke sh_tx_enqueue
                elseif hid == 0x51 then                 // DOWN -> ESC[B
                    t0 = 'B'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke sh_tx_enqueue
                elseif hid == 0x4f then                 // RIGHT -> ESC[C
                    t0 = 'C'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke sh_tx_enqueue
                elseif hid == 0x50 then                 // LEFT -> ESC[D
                    t0 = 'D'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke sh_tx_enqueue
                elseif hid == 0x4a then                 // HOME -> ESC[H
                    t0 = 'H'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke sh_tx_enqueue
                elseif hid == 0x4d then                 // END -> ESC[F
                    t0 = 'F'
                    mem8[a0 + 2] = t0
                    a1 = 3
                    invoke sh_tx_enqueue
                elseif hid == 0x49 then                 // INS -> ESC[2~
                    t0 = '2'
                    mem8[a0 + 2] = t0
                    t0 = '~'
                    mem8[a0 + 3] = t0
                    a1 = 4
                    invoke sh_tx_enqueue
                elseif hid == 0x4c then                 // DEL -> ESC[3~
                    t0 = '3'
                    mem8[a0 + 2] = t0
                    t0 = '~'
                    mem8[a0 + 3] = t0
                    a1 = 4
                    invoke sh_tx_enqueue
                elseif hid == 0x4b then                 // PGUP -> ESC[5~
                    t0 = '5'
                    mem8[a0 + 2] = t0
                    t0 = '~'
                    mem8[a0 + 3] = t0
                    a1 = 4
                    invoke sh_tx_enqueue
                elseif hid == 0x4e then                 // PGDN -> ESC[6~
                    t0 = '6'
                    mem8[a0 + 2] = t0
                    t0 = '~'
                    mem8[a0 + 3] = t0
                    a1 = 4
                    invoke sh_tx_enqueue
                end
            .done:
            end
            ret
        end

    // drain_input() — Reads batched InputEvents via DEV_OP_INPUT_READ, handles IN_OVERFLOW_RESET & keys!
    align 4
    drain_input:
        do
            let nread @ abi.s0, idx @ abi.s1, evp @ abi.s2, tries @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, in_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    goto .done
                end
                tries = 0
                while tries <u 8 do
                    a0 = sc.SYS_DEV_CONTROL
                    movi @a1, H_FB_INPUT
                    a2 = devt.DEV_OP_INPUT_READ
                    addr @a3, in_ev_buf
                    a4 = IN_READ_BATCH
                    a5 = 0
                    invoke usys.u_syscall5
                    if r1 ~= err.OK then
                        break
                    end
                    if r0 == 0 then
                        break
                    end
                    nread = r0
                    idx = 0
                    while idx <u nread do
                        evp = idx
                        t0 = devt.InputEvent.SIZE
                        evp *= t0
                        addr @t0, in_ev_buf
                        evp += t0

                        t0 = mem16[evp + devt.InputEvent.kind]
                        if t0 == devt.IN_OVERFLOW_RESET then
                            // Resync & acknowledge overflow epoch so kernel resumes delivery!
                            a4:32 = mem32[evp + devt.InputEvent.b]
                            a4 <<= 32
                            t1:32 = mem32[evp + devt.InputEvent.a]
                            a4 |= t1
                            a0 = sc.SYS_DEV_CONTROL
                            movi @a1, H_FB_INPUT
                            a2 = devt.DEV_OP_INPUT_SNAPSHOT
                            addr @a3, in_snap_buf
                            a5 = 0
                            invoke usys.u_syscall5
                        elseif t0 == devt.IN_KEY then
                            t1 = mem16[evp + devt.InputEvent.flags]
                            t0 = devt.KEY_DOWN | devt.KEY_REPEAT
                            t1 &= t0
                            if t1 ~= 0 then
                                a0:32 = mem32[evp + devt.InputEvent.code]
                                a0 &= 0xffff
                                a1:32 = mem32[evp + devt.InputEvent.mods]
                                invoke translate_hid_key
                            end
                        elseif t0 == devt.IN_POINTER_MOVE then
                            t1 = mem16[evp + devt.InputEvent.flags]
                            t1 &= devt.PTR_F_ABS
                            if t1 ~= 0 then
                                // Scale 0..32767 -> 0..FB_W-1 / 0..FB_H-1
                                a0:32 = mem32[evp + devt.InputEvent.c]
                                movi @t0, FB_W
                                a0 *= t0
                                a0 >>= 15
                                movi @t0, FB_W - 1
                                if a0 >u t0 then
                                    a0 := t0
                                end
                                addr @t0, ptr_x
                                mem64[t0] = a0
                                a0:32 = mem32[evp + devt.InputEvent.d]
                                movi @t0, FB_H
                                a0 *= t0
                                a0 >>= 15
                                movi @t0, FB_H - 1
                                if a0 >u t0 then
                                    a0 := t0
                                end
                                addr @t0, ptr_y
                                mem64[t0] = a0
                            else
                                // Signed i32 relative delta a/b clamped to [0, FB_W-1] / [0, FB_H-1]
                                a0:32 = mem32[evp + devt.InputEvent.a]
                                a1 := a0
                                movi @t0, 0x80000000
                                a1 &= t0
                                if a1 ~= 0 then
                                    movi @t0, 0xffffffff00000000
                                    a0 |= t0
                                end
                                addr @t0, ptr_x
                                t1 = mem64[t0]
                                t1 += a0
                                if t1 <s 0 then
                                    t1 = 0
                                end
                                movi @a1, FB_W - 1
                                if t1 >s a1 then
                                    t1 := a1
                                end
                                mem64[t0] = t1
                                a0:32 = mem32[evp + devt.InputEvent.b]
                                a1 := a0
                                movi @t0, 0x80000000
                                a1 &= t0
                                if a1 ~= 0 then
                                    movi @t0, 0xffffffff00000000
                                    a0 |= t0
                                end
                                addr @t0, ptr_y
                                t1 = mem64[t0]
                                t1 += a0
                                if t1 <s 0 then
                                    t1 = 0
                                end
                                movi @a1, FB_H - 1
                                if t1 >s a1 then
                                    t1 := a1
                                end
                                mem64[t0] = t1
                            end
                            addr @t0, ptr_vis
                            t1 = 1
                            mem64[t0] = t1
                            addr @t0, dirty
                            mem64[t0] = t1
                        elseif t0 == devt.IN_POINTER_BTN then
                            t1 = mem16[evp + devt.InputEvent.flags]
                            t1 &= devt.KEY_DOWN
                            if t1 ~= 0 then
                                addr @t0, has_serial
                                t0 = mem64[t0]
                                if t0 ~= 0 then
                                    movi @a0, H_FB_SERIAL
                                    addr @a1, str_ptr_click
                                    a2 = 15
                                    invoke stream_write_all
                                end
                            end
                        end
                        idx += 1
                    end
                    tries += 1
                end
                invoke flush_shell_tx
                // Immediately present cursor/input updates without waiting for a timer!
                invoke try_present_now
            .done:
            end
            ret
        end

    // drain_serial() — Reads bytes from H_FB_SERIAL until ERR_AGAIN and forwards via unified sh_tx_buf.
    align 4
    drain_serial:
        do
            let nread @ abi.s0, has_sh @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, has_shell_io
                has_sh = mem64[t0]
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, H_FB_SERIAL
                addr @a2, rx_buf
                a3 = 256
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    goto .done
                end
                if r0 == 0 then
                    goto .done
                end
                nread = r0
                if has_sh ~= 0 then
                    addr @a0, rx_buf
                    a1 := nread
                    invoke sh_tx_enqueue
                    invoke flush_shell_tx
                end
                goto .loop
            .done:
            end
            ret
        end

    // drain_shell_io() — Reads bytes from H_FB_SHELL_IO until ERR_AGAIN:
    //   1. Mirrors EVERY byte verbatim to H_FB_SERIAL (if present).
    //   2. Feeds every byte into fb_term_put_byte and arms 33 ms coalesce timer.
    //   3. Sets shell_eof=1 on peer close / EOF.
    align 4
    drain_shell_io:
        do
            let nread @ abi.s0, idx @ abi.s1, has_ser @ abi.s2, got_any @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, has_serial
                has_ser = mem64[t0]
                got_any = 0
            .loop:
                a0 = sc.SYS_STREAM_READ
                movi @a1, H_FB_SHELL_IO
                addr @a2, rx_buf
                a3 = 256
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                t0 = err.ERR_AGAIN
                if r1 == t0 then
                    goto .done
                end
                if r1 ~= err.OK then
                    addr @t0, shell_eof
                    t1 = 1
                    mem64[t0] = t1
                    goto .done
                end
                if r0 == 0 then
                    addr @t0, shell_eof
                    t1 = 1
                    mem64[t0] = t1
                    goto .done
                end

                nread = r0
                got_any = 1

                // 1. Mirror verbatim to physical serial ByteStream FIRST
                if has_ser ~= 0 then
                    movi @a0, H_FB_SERIAL
                    addr @a1, rx_buf
                    a2 := nread
                    invoke stream_write_all
                end

                // 2. Feed into graphical framebuffer terminal
                idx = 0
                while idx <u nread do
                    addr @t0, rx_buf
                    a0 = mem8[t0 + idx]
                    invoke fb_term_put_byte
                    idx += 1
                end
                goto .loop

            .done:
                if got_any ~= 0 then
                    addr @t0, dirty
                    t1 = 1
                    mem64[t0] = t1
                    invoke arm_draw_timer
                end
            end
            ret
        end

    // setup_display() — Queries H_FB_DISP, acquires lease, commits 640x480 mode,
    // creates & maps 300-page (1,228,800 B) RW XRGB8888 backing VmObj, imports backing_id.
    align 4
    setup_display:
        do
            let vmo @ abi.s0, va @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, align 16
                addr @t0, disp_ready
                t1 = 0
                mem64[t0] = t1

                addr @t0, has_disp
                t1 = mem64[t0]
                if t1 == 0 then
                    goto .done
                end

                // 1. Query display device info via SYS_DEV_QUERY
                a0 = sc.SYS_DEV_QUERY
                movi @a1, H_FB_DISP
                addr @a2, dev_info
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                // 2. Acquire exclusive display lease via SYS_DEV_LEASE_ACQUIRE
                a0 = sc.SYS_DEV_LEASE_ACQUIRE
                movi @a1, H_FB_DISP
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end

                // 3. Modeset commit 640x480 FMT_XRGB8888 (best-effort)
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, H_FB_DISP
                a2 = devt.DEV_OP_MODESET_COMMIT
                movi @a3, FB_W
                a3 <<= 32
                movi @t0, FB_H
                a3 |= t0
                a4 = devt.FMT_XRGB8888
                a5 = 0
                invoke usys.u_syscall5

                // 4. Create 300-page (1,228,800 B) framebuffer backing VmObj
                a0 = sc.SYS_VMOBJ_CREATE
                movi @a1, H_SLOT_SELF_JOB
                movi @a2, FB_BYTES
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                vmo = r0
                addr @t0, fb_vmo_h
                mem64[t0] = vmo

                // 5. Map VmObj RW into self VmSpace via u_sys_vm_map
                movi @a0, H_SLOT_SELF_SPACE
                a1 = 0
                a2 := vmo
                a3 = 0
                movi @a4, FB_BYTES
                a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    goto .done
                end
                va = r0
                addr @t0, fb_va
                mem64[t0] = va

                // 6. Import backing VmObj into Display endpoint -> backing_id
                a0 = sc.SYS_DEV_CONTROL
                movi @a1, H_FB_DISP
                a2 = devt.DEV_OP_PRESENT_IMPORT_BACKING
                a3 := vmo
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .done
                end
                addr @t0, backing_id
                mem64[t0] = r0

                addr @t0, disp_ready
                t1 = 1
                mem64[t0] = t1
            .done:
            end
            ret
        end

    // flush_and_exit() — Flushes any final dirty framebuffer frame cleanly and exits 0.
    align 4
    flush_and_exit:
        do
            let tries @ abi.s0, i @ abi.s1, drained @ abi.s2, ev_p @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                addr @t0, disp_ready
                t1 = mem64[t0]
                if t1 ~= 0 then
                    // If idle and dirty, submit final frame right away
                    addr @t0, in_flight
                    t1 = mem64[t0]
                    if t1 == 0 then
                        invoke try_present_now
                    end

                    // Wait for in-flight frame to finish (bounded) so final pixels reach scanout
                    tries = 0
                    while tries <u 4 do
                        addr @t0, in_flight
                        t1 = mem64[t0]
                        if t1 == 0 then
                            addr @t0, dirty
                            t1 = mem64[t0]
                            if t1 == 0 then
                                break
                            end
                            invoke try_present_now
                            addr @t0, in_flight
                            t1 = mem64[t0]
                            if t1 == 0 then
                                break
                            end
                        end

                        a0 = sc.SYS_PORT_WAIT
                        addr @t0, port_h
                        a1 = mem64[t0]
                        addr @a2, ev_buf
                        a3 = 8
                        a4 = 0
                        a5 = 0
                        invoke usys.u_syscall5
                        if r1 ~= err.OK then
                            break
                        end
                        drained = r0
                        i = 0
                        while i <u drained do
                            ev_p = i
                            ev_p <<= 6
                            addr @t0, ev_buf
                            ev_p += t0
                            t0 = mem16[ev_p + ipc.PortEvent.kind]
                            if t0 == ipc.PORT_EV_PRESENT_FB then
                                addr @t1, got_fb
                                a0 = 1
                                mem64[t1] = a0
                            elseif t0 == ipc.PORT_EV_BUF_RELEASE then
                                addr @t1, got_rel
                                a0 = 1
                                mem64[t1] = a0
                            end
                            addr @t0, got_fb
                            t0 = mem64[t0]
                            addr @t1, got_rel
                            t1 = mem64[t1]
                            if t0 ~= 0 then
                                if t1 ~= 0 then
                                    addr @t0, in_flight
                                    t1 = 0
                                    mem64[t0] = t1
                                end
                            end
                            i += 1
                        end
                        tries += 1
                    end
                end

                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // Entry point
    align 4
    _start:
        do
            let drained @ abi.s0, i @ abi.s1, ev_ptr @ abi.s2, ev_kind @ abi.s3, ev_key @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            // 1. Probe pre-wired handle slots BEFORE SYS_VMOBJ_CREATE / SYS_PORT_CREATE
            //    so newly allocated handles NEVER collide with optional Slot 5!
            movi @a0, H_FB_DISP
            invoke probe_handle
            addr @t0, has_disp
            mem64[t0] = r0

            movi @a0, H_FB_SERIAL
            invoke probe_handle
            addr @t0, has_serial
            mem64[t0] = r0

            movi @a0, H_FB_SHELL_IO
            invoke probe_handle
            addr @t0, has_shell_io
            mem64[t0] = r0

            movi @a0, H_FB_INPUT
            invoke probe_handle
            addr @t0, has_input
            mem64[t0] = r0

            // 2. Initialize terminal grid & splash content
            invoke fb_term_clear
            addr @t0, last_cur_col
            t1 = 0
            mem64[t0] = t1
            addr @t0, last_cur_row
            mem64[t0] = t1
            addr @t0, cur_attr
            mem64[t0] = t1
            addr @t0, esc_state
            mem64[t0] = t1
            addr @t0, in_flight
            mem64[t0] = t1
            addr @t0, got_fb
            mem64[t0] = t1
            addr @t0, got_rel
            mem64[t0] = t1
            addr @t0, timer_armed
            mem64[t0] = t1
            addr @t0, hdr_drawn
            mem64[t0] = t1
            addr @t0, present_seq
            mem64[t0] = t1
            addr @t0, shell_eof
            mem64[t0] = t1
            addr @t0, in_ready
            mem64[t0] = t1
            addr @t0, in_timer_arm
            mem64[t0] = t1
            addr @t0, sh_tx_head
            mem64[t0] = t1
            addr @t0, sh_tx_tail
            mem64[t0] = t1

            addr @a0, str_splash_1
            a1 = ATTR_EMERALD
            invoke fb_term_put_cstr
            addr @a0, str_splash_2
            a1 = ATTR_CYAN
            invoke fb_term_put_cstr

            addr @t0, dirty
            t1 = 1
            mem64[t0] = t1

            // 3. Setup 640x480 XRGB8888 display framebuffer (300 pages = 1,228,800 B) + optional keyboard seat
            invoke setup_display
            invoke setup_input

            // If neither display nor shell_io is available, exit cleanly
            addr @t0, disp_ready
            t0 = mem64[t0]
            addr @t1, has_shell_io
            t1 = mem64[t1]
            t0 |= t1
            if t0 == 0 then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end

            // 4. Create single Port (capacity 32)
            a0 = sc.SYS_PORT_CREATE
            movi @a1, H_SLOT_SELF_JOB
            a2 = 32
            a3 = 0
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                a0 = sc.SYS_PROC_EXIT
                a1 = 1
                a2 = 0
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
            end
            addr @t0, port_h
            mem64[t0] = r0

            // 5. Bind H_FB_SERIAL (SIG_READABLE, KEY_SERIAL=1)
            addr @t0, has_serial
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_SERIAL
                a3 = ipc.SIG_READABLE
                a4 = KEY_SERIAL
                a5 = 0
                invoke usys.u_syscall5
            end

            // 6. Bind H_FB_SHELL_IO (SIG_READABLE | SIG_PEER_CLOSED, KEY_SHELL_IO=2) if present
            addr @t0, has_shell_io
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_SHELL_IO
                a3 = ipc.SIG_READABLE | ipc.SIG_PEER_CLOSED
                a4 = KEY_SHELL_IO
                a5 = 0
                invoke usys.u_syscall5
            end

            // 6b. Bind H_FB_INPUT (SIG_READABLE, KEY_INPUT=5) for instant port-readiness wake-up!
            addr @t0, in_ready
            t1 = mem64[t0]
            if t1 ~= 0 then
                a0 = sc.SYS_PORT_BIND
                addr @t0, port_h
                a1 = mem64[t0]
                movi @a2, H_FB_INPUT
                a3 = ipc.SIG_READABLE
                a4 = KEY_INPUT
                a5 = 0
                invoke usys.u_syscall5
            end

            // 7. Present initial splash frame IMMEDIATELY at startup so QMP screendump sees it!
            invoke try_present_now

            // 8. Initial drain of any already-queued shell/serial/input events
            addr @t0, has_shell_io
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke drain_shell_io
            end
            addr @t0, has_serial
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke drain_serial
            end
            invoke drain_input

            // 9. Single-Port Event Loop (0% Idle CPU)
        .event_loop:
            addr @t0, shell_eof
            t1 = mem64[t0]
            if t1 ~= 0 then
                invoke flush_and_exit
            end

            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 8
            a4 = 0
            a5 = 0
            invoke usys.u_syscall5
            if r1 ~= err.OK then
                goto .event_loop
            end

            drained = r0
            i = 0
            while i <u drained do
                ev_ptr = i
                ev_ptr <<= 6                        // * PortEvent.SIZE (64)
                addr @t0, ev_buf
                ev_ptr += t0

                ev_kind = mem16[ev_ptr + ipc.PortEvent.kind]
                ev_key  = mem64[ev_ptr + ipc.PortEvent.user_key]

                if ev_kind == ipc.PORT_EV_PRESENT_FB then
                    addr @t0, got_fb
                    t1 = 1
                    mem64[t0] = t1
                    addr @t0, got_rel
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @t0, in_flight
                        t1 = 0
                        mem64[t0] = t1
                        invoke try_present_now
                    end
                elseif ev_kind == ipc.PORT_EV_BUF_RELEASE then
                    addr @t0, got_rel
                    t1 = 1
                    mem64[t0] = t1
                    addr @t0, got_fb
                    t1 = mem64[t0]
                    if t1 ~= 0 then
                        addr @t0, in_flight
                        t1 = 0
                        mem64[t0] = t1
                        invoke try_present_now
                    end
                elseif ev_kind == ipc.PORT_EV_TIMER then
                    if ev_key == KEY_INPUT then
                        addr @t0, in_timer_arm
                        t1 = 0
                        mem64[t0] = t1
                        invoke drain_input
                        invoke arm_input_timer
                    else
                        addr @t0, timer_armed
                        t1 = 0
                        mem64[t0] = t1
                        invoke try_present_now
                    end
                elseif ev_key == KEY_INPUT then
                    invoke drain_input
                elseif ev_key == KEY_SERIAL then
                    invoke drain_serial
                elseif ev_key == KEY_SHELL_IO then
                    invoke drain_shell_io
                    // Detect peer-closed via SIG_PEER_CLOSED in result0 or EV_F_PEER_CLOSED in flags
                    t0 = mem64[ev_ptr + ipc.PortEvent.result0]
                    t0 &= ipc.SIG_PEER_CLOSED
                    if t0 ~= 0 then
                        addr @t0, shell_eof
                        t1 = 1
                        mem64[t0] = t1
                    end
                    t0 = mem16[ev_ptr + ipc.PortEvent.flags]
                    t0 &= ipc.EV_F_PEER_CLOSED
                    if t0 ~= 0 then
                        addr @t0, shell_eof
                        t1 = 1
                        mem64[t0] = t1
                    end
                end

                i += 1
            end
            goto .event_loop
        end

    emit usys.text
end
