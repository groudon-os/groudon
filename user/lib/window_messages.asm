// user/lib/window_messages.asm — Groudon Plain-English Window & Graphics Protocol (0 bytes emitted)
// Blends Wayland (shared-memory VMO surfaces, explicit damage, capability isolation, 2-credit pacing)
// with X11 (server-side Catalina decorations, drag/resize/zoom/minimize, + retained draw-list mode).

// ---- Protocol Version & Limits ----
WIN_PROTO_VER          = 2
WIN_MAX_TITLE          = 48
WIN_MAX_DAMAGE         = 16
WIN_MAX_DRAW_BYTES     = 3968                // fits in one 4 KiB ChannelEnd message with header
WIN_MAX_CLIENTS        = 24
WIN_PIXELS_V1_SIZE     = 40                  // v1 WinPixelsReq size (offsets 0..39 preserved in v2)

// ---- Theme Modes ----
THEME_LIGHT            = 0
THEME_DARK             = 1

// ---- Window Flags (hex literals so Hydro .asm constant imports resolve them directly) ----
WIN_F_VISIBLE          = 0x01                // 1 << 0
WIN_F_MINIMIZED        = 0x02                // 1 << 1
WIN_F_ZOOMED           = 0x04                // 1 << 2
WIN_F_RESIZABLE        = 0x08                // 1 << 3
WIN_F_BUILTIN_TERM     = 0x10                // 1 << 4
WIN_F_CLOSABLE         = 0x20                // 1 << 5
WIN_F_UNIFIED_TITLE    = 0x40                // 1 << 6 — seamless Catalina utility titlebar (About This Mac style)
WIN_F_CLIENT_DECORATED = 0x80                // CSD: client owns entire window frame from (0, 0)
WIN_F_NO_SHADOW        = 0x100               // Suppress server outer Gaussian drop shadow
WIN_F_ALPHA_PREMUL     = 0x200               // Client pixel surface carries premultiplied ARGB8888 alpha
WIN_F_CORNER_CLIP      = 0x400               // Server applies AA rounded-corner clip to CSD surface

// ---- Pixel Formats (for WinPixelsReq.pixel_format) ----
PIX_FMT_XRGB8888        = 0
PIX_FMT_ARGB8888_PREMUL = 1

// ---- Resize Edge Bitmask (for WIN_MSG_START_RESIZE hdr.aux) ----
WIN_EDGE_TOP           = 0x01
WIN_EDGE_BOTTOM        = 0x02
WIN_EDGE_LEFT          = 0x04
WIN_EDGE_RIGHT         = 0x08

// ---- Window State Requests (for WIN_MSG_SET_STATE hdr.aux) ----
WIN_STATE_MINIMIZE     = 1
WIN_STATE_ZOOM         = 2
WIN_STATE_RESTORE      = 3

// ---- Pointer Event Kinds (for WinPointerEv.kind) ----
PTR_EV_ENTER           = 1
PTR_EV_MOVE            = 2
PTR_EV_LEAVE           = 3
PTR_EV_DOWN            = 4
PTR_EV_UP              = 5
PTR_EV_CANCEL          = 6

// ---- Client -> Desktop Message Kinds ----
WIN_MSG_OPEN           = 1                   // WinOpenReq: request a window
WIN_MSG_USE_PIXELS     = 2                   // WinPixelsReq + attached RO VmObj handle
WIN_MSG_SHOW_PIXELS    = 3                   // WinShowPixelsReq + inline WinRectU32[0..16]
WIN_MSG_SHOW_DRAWING   = 4                   // WinMsgHeader + packed draw-list op stream
WIN_MSG_SET_TITLE      = 5                   // WinTitleReq
WIN_MSG_CLOSE          = 6                   // WinMsgHeader (voluntary close)
WIN_MSG_ACTION         = 7                   // WinMsgHeader (aux: 1 = open Activity Monitor)
WIN_MSG_START_MOVE     = 8                   // WinMsgHeader (serial = live press_serial)
WIN_MSG_START_RESIZE   = 9                   // WinMsgHeader (serial = live press_serial, aux = WIN_EDGE_*)
WIN_MSG_SET_STATE      = 10                  // WinMsgHeader (aux = WIN_STATE_*)
WIN_MSG_ACK_CONFIG     = 11                  // WinMsgHeader (serial = config_serial)

// ---- Desktop -> Client Message Kinds ----
WIN_MSG_READY          = 101                 // WinConfigEv: initial window size & theme
WIN_MSG_RESIZED        = 102                 // WinConfigEv: new content size
WIN_MSG_FOCUS          = 103                 // WinFocusEv: 1=focused, 0=unfocused
WIN_MSG_THEME          = 104                 // WinConfigEv: Light/Dark theme switched
WIN_MSG_PLEASE_CLOSE   = 105                 // WinMsgHeader: red traffic light clicked
WIN_MSG_INPUT          = 106                 // WinMsgHeader + 48B InputEvent (window-local coords!)
WIN_MSG_FRAME_SHOWN    = 107                 // WinFrameEv: frame presented on display
WIN_MSG_PIXELS_FREE    = 108                 // WinFrameEv: pixel buffer slot safe to reuse
WIN_MSG_MOUSE          = 109                 // WinMouseEv: logical window-local pointer press/release!
WIN_MSG_POINTER        = 110                 // WinPointerEv: enter/move/leave/down/up/cancel + Q24.8 local coords + press_serial
WIN_MSG_SCALE          = 111                 // WinConfigEv: live output scale changed

// ---- Desktop <-> Supervisor Launch Message Kinds ----
SUP_MSG_LAUNCH_APP     = 201                 // Desktop -> Supervisor: launch allowlisted app + attach window chan
SUP_MSG_APP_STARTED    = 202                 // Supervisor -> Desktop: app launched (with window ChannelEnd handle)
SUP_MSG_APP_FAILED     = 203                 // Supervisor -> Desktop: launch failed (err in pad/flags)
SUP_MSG_LEDGER_DATA    = 204                 // Supervisor -> Desktop: initial/reloaded /icons.toml bytes
SUP_MSG_SAVE_LEDGER    = 205                 // Desktop -> Supervisor: persist edited /icons.toml atomically to GFS
SUP_MSG_SHUTDOWN       = 206                 // Desktop -> Supervisor: clean system shutdown (Groudon menu -> Shut Down)

// ---- Retained Draw-List Opcodes (4-byte aligned records: op:u8, flags:u8, len:u16) ----
DRAW_OP_FILL           = 1                   // {x:i16, y:i16, w:u16, h:u16, color:u32} (16 B)
DRAW_OP_ROUND_RECT     = 2                   // {x:i16, y:i16, w:u16, h:u16, radius:u16, pad:u16, color:u32} (20 B)
DRAW_OP_TEXT           = 3                   // {x:i16, y:i16, color:u32, text_len:u16, pad:u16, bytes[...]} (16+align4)
DRAW_OP_LINE_H         = 4                   // {x:i16, y:i16, w:u16, pad:u16, color:u32} (16 B)
DRAW_OP_GRAD_V         = 5                   // {x:i16, y:i16, w:u16, h:u16, top_col:u32, bot_col:u32} (20 B)
DRAW_OP_CIRCLE         = 6                   // {cx:i16, cy:i16, r:u16, pad:u16, color:u32} (16 B)
DRAW_OP_ICON           = 7                   // {x:i16, y:i16, size:u16, flags:u16, icon_id:u32} (16 B)
DRAW_OP_TEXT_STYLED    = 8                   // {x:i16, y:i16, color:u32, ppem_pt:u16, text_len:u16, fs_flags:u32, utf8[...]} (20+align4)
DRAW_OP_OS_EMBLEM      = 9                   // {x:i16, y:i16, diameter:u16, flags:u16, style:u32} (16 B — circular Catalina medallion)
DRAW_OP_WIDGET         = 10                  // {x:i16, y:i16, w:u16, h:u16, kind:u32, extra:u32} (20 B — native Catalina AppKit widget)

// Native macOS Catalina AppKit widget kinds for DRAW_OP_WIDGET
WIDGET_PUSH_BTN        = 1                   // Standard raised Catalina push button (3D micro-bevel + specular + shadow)
WIDGET_PRIMARY_BTN     = 2                   // Default accent-blue Catalina gradient push button
WIDGET_TOOLBAR_BTN     = 3                   // Subtle raised Catalina toolbar button
WIDGET_SEG_TRACK       = 4                   // Catalina segmented control track (extra = segment count)
WIDGET_SEG_ACTIVE      = 5                   // Catalina active segmented tab pill (extra: 0=neutral toolbar, 1=accent blue)
WIDGET_CHECKBOX        = 6                   // Catalina 14pt checkbox (extra: 0=unchecked, 1=checked)
WIDGET_RADIO           = 7                   // Catalina 14pt radio button (extra: 0=unselected, 1=selected)
WIDGET_SEARCH          = 8                   // Catalina recessed search field with AA magnifying glass
WIDGET_POPUP_BTN       = 9                   // Catalina pop-up menu button with blue double-chevron cap
WIDGET_SLIDER          = 10                  // Catalina tinted Aqua slider + circular knob (extra = 0..100)
WIDGET_PROGRESS        = 11                  // Catalina recessed capsule progress bar (extra = 0..100)
WIDGET_DISCLOSURE      = 12                  // Catalina AA disclosure triangle (extra: 0=collapsed, 1=expanded)
WIDGET_GROUP_BOX       = 13                  // Catalina subtle inset rounded group box
WIDGET_TEXT_FIELD      = 14                  // Catalina square-bezel NSTextField (extra: WIDGET_ST_FOCUSED | 0x02=placeholder)
WIDGET_PULLDOWN_BTN    = 15                  // Catalina neutral bezel pull-down button + single downward chevron
WIDGET_STEPPER         = 16                  // Catalina 13x21pt vertical up/down NSStepper (extra: 1=up_prs, 2=dn_prs, DISABLED)
WIDGET_SCROLLBAR       = 17                  // Catalina scrollbar (extra: pos_pct[0..7] | (thumb_pct[8..15]) | 0x10000=track)
WIDGET_ACCENT_SWATCH   = 18                  // Catalina 16pt Aqua color swatch (extra: aid[0..2] | 0x100=sel | 0x200=auto_sys)
WIDGET_BADGE           = 19                  // Catalina capsule pill badge (extra: 0=accent, 1=red, 2=neutral, 3=green)

// Shared Widget State Flags in DRAW_OP_WIDGET `extra` (bits 8..15; WIDGET_SLIDER uses 0x100 for ticks)
WIDGET_ST_HOVER        = 0x0100
WIDGET_ST_PRESSED      = 0x0200
WIDGET_ST_INACTIVE     = 0x0400
WIDGET_ST_DISABLED     = 0x0800
WIDGET_ST_FOCUSED      = 0x1000

// WIN_MSG_ACTION aux IDs
WIN_ACT_OPEN_ACTMON    = 1
WIN_ACT_TOGGLE_THEME   = 2
WIN_ACT_SET_ACCENT_0   = 16                  // 16..23 -> set global Catalina Accent Color (0..7)

// ---- General Desktop FontService Face IDs (for DRAW_OP_TEXT_STYLED) ----
FONT_FACE_SANS         = 0                   // IBM Plex Sans Regular
FONT_FACE_SANS_BOLD    = 1                   // IBM Plex Sans SemiBold
FONT_FACE_SERIF        = 2                   // IBM Plex Serif Regular
FONT_FACE_MONO         = 3                   // IBM Plex Mono Regular

// ---- Icon Theme IDs & Canonical System Icon IDs (apps consume u32 IDs, never paths or image copies!) ----
ICON_THEME_WHITESUR    = 0
ICON_THEME_MCMOJAVE    = 1

ICON_ID_TERMINAL       = 1
ICON_ID_FILES          = 2
ICON_ID_INFO           = 3
ICON_ID_CLOCK          = 4
ICON_ID_NOTES          = 5
ICON_ID_SETTINGS       = 6
ICON_ID_FOLDER         = 7
ICON_ID_TRASH          = 8
ICON_ID_TRASH_FULL     = 9
ICON_ID_APP            = 10
ICON_ID_TEXT_FILE      = 11
ICON_ID_SCRIPT         = 12
ICON_ID_HOME           = 13
ICON_ID_DOCUMENTS      = 14
ICON_ID_DOWNLOADS      = 15
ICON_ID_NETWORK        = 16
ICON_ID_SEARCH         = 17
ICON_ID_CALCULATOR     = 18
ICON_ID_CALENDAR       = 19
ICON_ID_BROWSER        = 20
ICON_ID_MUSIC          = 21
ICON_ID_PHOTOS         = 22
ICON_ID_MAIL           = 23
ICON_ID_STORE          = 24
ICON_ID_ICONS          = 25
ICON_ID_CODE           = 26
ICON_ID_CAMERA         = 27
ICON_ID_WEATHER        = 28
ICON_ID_MAPS           = 29
ICON_ID_ARCHIVE        = 30
ICON_ID_DISK           = 31
ICON_ID_POWER          = 32

// ---- Semantic Theme Color IDs (low 8 bits when DRAW_COL_RAW bit 31 is 0) ----
DRAW_COL_RAW           = 0x80000000          // if set, low 24 bits are literal 0x00RRGGBB (alpha 0xFF)
THEME_COL_WINDOW_BG    = 1
THEME_COL_CONTROL_BG   = 2
THEME_COL_LABEL        = 3
THEME_COL_SECONDARY    = 4
THEME_COL_ACCENT       = 5
THEME_COL_HAIRLINE     = 6
THEME_COL_CARD_BG      = 7
THEME_COL_TAB_ACTIVE   = 8
THEME_COL_BTN_BORDER   = 9
THEME_COL_SEG_ACT_TEXT = 10
THEME_COL_SEG_INA_TEXT = 11
THEME_COL_TERTIARY     = 12

// ---- Frozen Wire Structs ----
struct WinMsgHeader, layout=c
    kind:         u16                        // +0x00 WIN_MSG_*
    flags:        u16                        // +0x02
    size:         u32                        // +0x04 total message byte length
    serial:       u32                        // +0x08 monotonic serial / frame id
    aux:          u32                        // +0x0C buffer slot / err / extra
end
assert WinMsgHeader.SIZE == 16

struct WinOpenReq, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    width:        u32                        // +0x10 requested content width
    height:       u32                        // +0x14 requested content height
    min_w:        u32                        // +0x18 minimum content width
    min_h:        u32                        // +0x1C minimum content height
    win_flags:    u32                        // +0x20 WIN_F_*
    title_len:    u32                        // +0x24 bytes in title (0..47)
    title:        u8[48]                     // +0x28 UTF-8 title
end
assert WinOpenReq.SIZE == 88

struct WinPixelsReq, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    width:        u32                        // +0x10 pixel width
    height:       u32                        // +0x14 pixel height
    stride_bytes: u32                        // +0x18 bytes per row
    buffers:      u32                        // +0x1C 1 or 2 buffer slots inside VMO
    slot_stride:  u64                        // +0x20 byte offset between buffer 0 and buffer 1
    pixel_format: u32                        // +0x28 PIX_FMT_*
    pool_gen:     u32                        // +0x2C monotonic client VMO pool generation
end
assert WinPixelsReq.SIZE == 48

struct WinRectU32, layout=c
    x:            u32                        // +0x00 damage rect X (px)
    y:            u32                        // +0x04 damage rect Y (px)
    w:            u32                        // +0x08 damage rect width (px)
    h:            u32                        // +0x0C damage rect height (px)
end
assert WinRectU32.SIZE == 16

struct WinShowPixelsReq, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    slot:         u32                        // +0x10 buffer slot (0 or 1)
    dmg_count:    u32                        // +0x14 0..16 inline WinRectU32s following struct
end
assert WinShowPixelsReq.SIZE == 24

struct WinConfigEv, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    width:        u32                        // +0x10 content width
    height:       u32                        // +0x14 content height
    theme:        u32                        // +0x18 THEME_LIGHT / THEME_DARK
    focused:      u32                        // +0x1C 1 if focused
    scale_q16:    u32                        // +0x20 65536 = 1.00x, 131072 = 2.00x Retina
    native_w:     u32                        // +0x24 exact physical backing width in px for 1:1 Retina
    native_h:     u32                        // +0x28 exact physical backing height in px for 1:1 Retina
    win_flags:    u32                        // +0x2C authoritative server window flags/state
end
assert WinConfigEv.SIZE == 48

struct WinLaunchReq, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    name_len:     u32                        // +0x10
    pad:          u32                        // +0x14
    name:         u8[40]                     // +0x18 e.g. "clock", "info", "files"
end
assert WinLaunchReq.SIZE == 64

struct WinMouseEv, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    x:            i32                        // +0x10 logical content X (relative to w.x + 1)
    y:            i32                        // +0x14 logical content Y (relative to w.y + title_h; <0 in unified bar!)
    btn:          u32                        // +0x18 1 = left, 2 = right
    down:         u32                        // +0x1C 1 = press, 0 = release
end
assert WinMouseEv.SIZE == 32

struct WinPointerEv, layout=c
    hdr:          WinMsgHeader               // +0x00 (16 B)
    kind:         u32                        // +0x10 PTR_EV_*
    x_q8:         i32                        // +0x14 logical window-local X in Q24.8 points
    y_q8:         i32                        // +0x18 logical window-local Y in Q24.8 points
    btn:          u32                        // +0x1C 1 = left, 2 = right
    mods:         u32                        // +0x20 keyboard modifier mask
    press_serial: u32                        // +0x24 authoritative press serial for START_MOVE/START_RESIZE
end
assert WinPointerEv.SIZE == 40
