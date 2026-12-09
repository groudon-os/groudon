# elementary OS 8 Terminal — Clean-Room Functionality Specification

> **Reference baseline:** elementary OS 8 Terminal (`io.elementary.terminal`).
> **Scope:** Complete user-facing behavioral specification covering application & window lifecycle, multi-tab management, VT/ANSI terminal emulation, shell integration & completion notifications, selection/clipboard & unsafe paste protection, inline search, themes & color preferences, font zoom, URI detection, context menus, configuration, and keyboard shortcuts.
> **Clean-room note:** Upstream delegates low-level VT rendering/parsing to VTE; §3 defines the full VT/ANSI terminal emulation contract required for behavioral parity with interactive shells and full-screen TUI applications. Where upstream has subtle quirks or platform-specific mechanics (e.g., `/proc/<pid>/cwd`, D-Bus shell hooks, or middle-click paste), both the exact upstream behavior and the clean-room platform-neutral contract are documented.

---

## 1. Application, Command-Line & Window Lifecycle

### 1.1 Single-Instance Model & Command-Line Invocation
- Terminal runs as a **single-instance** desktop application (`io.elementary.terminal`). Launching it again forwards command-line flags and invoking working directory to the running primary instance.
- **Command-line options:**
  | Flag | Argument | Behavior |
  | :--- | :--- | :--- |
  | `-v`, `--version` | — | Prints `<project-name> <version>` to stdout and exits `0` locally without activating the primary instance. |
  | `-h`, `--help` | — | Prints usage help (including `[-- COMMAND…]`) and exits `0`. |
  | `-n`, `--new-window` | — | Forces opening a new top-level window instead of reusing the active window. |
  | `-t`, `--new-tab` | — | Forces opening a new tab at the working directory even if a tab for that directory already exists. |
  | `-w`, `--working-directory` | `DIR` | Sanitizes `DIR` relative to the caller's working directory (expands leading `~`, `.`, `..`, strips control whitespace, collapses `//`, unescapes URI encoding), sets it as the invocation working directory, and implicitly enables `-t` (`new-tab`). |
  | `-e`, `--execute` | `PROGRAM` (repeatable) | Opens one new tab per non-empty `PROGRAM` string and executes it in the tab's shell. |
  | `-x`, `--commandline` | `COMMAND` (and remaining args) | Consumes the remainder of the command line (equivalent to `-- COMMAND…`), joins arguments with spaces, and executes the resulting command line in a new tab. Cannot be combined in the same short flag cluster with `-w` or `-e`. |
  | `-m`, `--minimized` | — | Opens/presents the target window in a minimized state instead of raising/focusing it. |
- **Desktop launcher & file-manager integration:**
  - Quicklist actions: **New Window** (`-n`) and **New Root Tab** (`-e "sudo -s"`).
  - Directory handler (`inode/directory`): invokes `-w %u` ("Open in Terminal").
- **Startup tab resolution & deduplication:**
  1. If no window exists (`is_first_window`) or `-n` was passed, a new window is created; otherwise the currently active window is targeted.
  2. If `-e` or `-x` commands were supplied, a new tab is opened for each command (and any `-t` flag is ignored because commands already open tabs).
  3. If the target window still has 0 tabs (first launch without `-t` and without commands), saved session tabs are restored first (§2.5).
  4. If `-t` was specified without commands, or if the window still has 0 tabs after restoration, a tab is opened at the invocation working directory.
  5. **Duplicate-directory suppression:** When adding a tab for a directory with **no command** and **`create_new_tab == false`**, Terminal scans existing tabs in the target window; if any tab's current shell working directory resolves to the same path, that existing tab is returned and selected instead of opening a duplicate.
  6. Newly opened tabs are selected; when restoring saved tabs with no new tab created, the persisted `focused-tab` index is selected.

### 1.2 Window Layout, Chrome & Geometry Persistence
- **Minimum size:** `600 × 400` logical px. **Default size:** `1024 × 700` logical px.
- **Window structure (top to bottom):**
  1. **HeaderBar (CSD, raised-border top bar style):**
     - **Center (`title_stack`, strictly centered):** Vertical slide stack (`SLIDE_UP_DOWN`) toggling between the single-line ellipsized window **Title Label** and the inline **Search Toolbar** (§5).
     - **Trailing end (left-to-right):**
       1. **New Tab button** (`list-add-symbolic`, wrapped in a `SLIDE_LEFT` revealer): visible **only** when the Tab Bar is hidden (auto-hidden single tab).
       2. **Find toggle button** (`edit-find-symbolic`): toggles the inline Search Toolbar. Tooltip dynamically switches between `"Find…"` (`Ctrl+Shift+F`) and `"Hide find bar"` (`Escape`, `Ctrl+Shift+F`).
       3. **Settings menu button** (`open-menu-symbolic`, non-focusable): opens the **Settings Popover** (§6.2).
       4. **Exit FullScreen button** (`view-restore-symbolic`, titlebutton style, non-focusable): hidden by default; visible only while fullscreened (`F11`).
  2. **Tab Bar** (`always-show` or `auto-hide` when single tab):
     - Non-expanding tabs, inverted tab-bar style, leading `+` New Tab button, trailing **Closed Tabs** history menu button (`document-open-recent-symbolic`).
  3. **Terminal Canvas Overlay:**
     - Hosts the active tab's scrollable terminal viewport (`9 px` horizontal inner padding) plus the transient floating **Zoom Overlay** bar (§7.2).
- **Alpha transparency & window states:**
  - The window background is transparent by default so custom color palettes with alpha channels render translucent terminal backgrounds.
  - When **maximized** or **tiled**, the window background switches to opaque `#000000` to prevent bleed-through artifacts.
- **Fullscreen (`F11`):**
  - Entering fullscreen sets HeaderBar window controls to close-only (`"close:"`) and reveals the `Exit FullScreen` button.
  - Exiting fullscreen restores default window controls and hides the `Exit FullScreen` button.
- **Geometry persistence (first window only):**
  - `window-width`, `window-height`, and `is-maximized` are bound and persisted for the first window. Maximized state is applied after presenting so unmaximizing restores the saved dimensions rather than shrinking to minimum size.
- **New Window (`Ctrl+Shift+N`):**
  - Opens a new window matching the active window's minimum size request with a single tab at the active terminal's working directory (or Home if no window is active).
- **Quit (`Ctrl+Shift+Q`):**
  - Requests close on every open window sequentially (each window runs its foreground-process confirmation check if busy).
- **Focus-in persistence:**
  - When a window receives focus, after a `20 ms` debounce timer, it saves its open tab list and zoom levels as the latest session state and focuses its active terminal widget.

---

## 2. Multi-Tab Lifecycle & Management

### 2.1 Tab Operations
| Operation | Triggers | Behavior |
| :--- | :--- | :--- |
| **New Tab** | `Ctrl+Shift+T`, Tab Bar `+` button, HeaderBar `+` button (when tab bar hidden) | Opens a new tab at the active tab's working directory if `follow-last-tab == true`, otherwise at the user's Home directory. Inherits the currently active tab's `font_scale` (or persisted default `zoom` if first tab). |
| **Duplicate Tab** | `Ctrl+Shift+D`, Tab context menu → *Duplicate Tab* | Opens a new tab at the target tab's current shell working directory. When invoked from the tab context menu, inserts immediately after the target tab (`pos + 1`); when invoked by shortcut, appends to the end of the tab bar. |
| **Close Tab** | `Ctrl+Shift+W`, tab close button, middle-click tab, Tab menu → *Close Tab* | Checks for an active foreground process (§2.4). If confirmed (or idle), terminates the foreground process and shell, records the tab's CWD in Closed Tabs history (if `save-exited-tabs == true`), and removes the tab. **Closing the last tab closes and destroys the window.** |
| **Close Tabs to the Right** | Tab menu → *Close Tabs to the Right* | Closes all tabs with index `> target_index` (each running foreground-process confirmation) and selects the target tab. Disabled on the rightmost tab. |
| **Close Other Tabs** | Tab menu → *Close Other Tabs* | Closes every tab except the target tab (each running confirmation) and selects the target tab. Disabled when `n_pages <= 1`. |
| **Reload Tab** | `Ctrl+Shift+R`, `Ctrl+F5`, Tab menu → *Reload* | Records the tab's current shell location, prompts confirmation if a foreground process is active (§2.4), then interrupts pending input and feeds `reset;cd '<saved_cwd>';clear\n`. |
| **Reorder Tab** | Drag tab horizontally within tab bar, `Ctrl+Alt+Left`, `Ctrl+Alt+Right` | Moves tab backward or forward by one slot and persists updated tab order. |
| **Move Tab to New Window / Detach** | Drag tab out of tab bar, Tab menu → *Open in New Window* | Creates a new empty window (without spawning a default tab) and transfers the live terminal session intact into it. Disabled in menu when `n_pages <= 1`; dragging out the sole remaining tab is disallowed. |
| **Move Tab Between Windows** | Drag tab from one Terminal window's tab bar onto another's | Re-parents the live terminal session to the destination window, reconnects window signals, and updates saved tab lists. |
| **Restore Closed Tab** | Closed Tabs button (tab bar trailing end) → select path | Opens a new tab at the selected directory and removes that entry from the Closed Tabs menu. When the last history item is removed, the menu model is cleared (button becomes inactive). |
| **Cycle Tabs** | `Ctrl+Tab` / `Ctrl+Page_Down` (Next), `Ctrl+Shift+Tab` / `Ctrl+Page_Up` (Previous) | Switches to `(index ± 1 + n_pages) % n_pages` (wraps around). |
| **Jump to Nth Tab** | `Alt+1`–`Alt+8`, `Alt+9` (last tab) | Active when `alt-changes-tab == true` (default). `Alt+1`..`Alt+8` selects tab `0`..`7` if it exists; `Alt+9` always selects the rightmost tab (`n_pages - 1`). Consumes the key so shells do not enter digit-argument mode. |

### 2.2 Tab Number Hints
- Holding `Left Alt` for the system long-press duration (or pressing `Alt+0` / `Alt+KP_0` while `alt-changes-tab == true`) temporarily prefixes every tab's title with its 1-based index: `(1) …`, `(2) …`, etc.
- Releasing any key or losing focus on the tab view immediately cancels the pending timer and strips the `(N) ` prefixes.

### 2.3 Tab Titles, Disambiguation & Window Title
- **Tab title priority:**
  1. If the tab was launched with an explicit program (`-e` / `-x`) and that program is still active (`program_string != ""`), the tab title displays `program_string`.
  2. Otherwise, the tab title displays the **basename** of `current_working_directory`.
  3. If the working directory is empty or `"/"`, the tab title falls back to `"Terminal"`.
- **Same-basename disambiguation:**
  - Whenever a tab's working directory changes or a tab is removed, all tabs in the window are compared pairwise.
  - If two distinct tabs share the same basename (`term1_name == term2_name`) while pointing to different full paths (`term1_path != term2_path`), parent directory segments are prepended iteratively to both labels until the prefixes diverge (e.g., `/home/alice/a/src` and `/home/alice/b/src` become `a/src` and `b/src`).
- **Tab tooltip:** Continuously bound to the tab's full `current_working_directory`.
- **Window title priority:**
  1. Active terminal's `window_title` set by OSC 0 / OSC 2 escape sequences, if non-empty.
  2. Active terminal's `current_working_directory`, if non-empty.
  3. Default fallback `"Terminal"`.
  - Refreshed on tab switch, `window_title_changed`, `cwd_changed`, and `foreground_process_changed`.
- **Tab switching side effects:**
  - Updates window title, transfers keyboard focus to the newly selected terminal, hides any visible Zoom Overlay, and clears the tab's status badge (`COMPLETED`, `ERROR`, `ATTENTION`) back to `NONE` (leaves `WORKING` untouched).

### 2.4 Busy-Process Confirmation & Shell Exit Lifecycle
- **Foreground process detection:** A tab is considered busy (`has_foreground_process() == true`) when its child shell has not exited and the terminal session's active foreground process group ID differs from the shell's own PID (`tcgetpgrp(pty) != shell_pid`, or equivalent foreground child process check).
- **Modal confirmation dialog (`ForegroundProcessDialog`):**
  - Icon: `dialog-warning`.
  - Secondary text (all triggers): *"There is an active process on this tab. If you continue, the process will end."*
  - Buttons: **Cancel** (default safe escape) and a destructive-styled action button.
  | Trigger | Primary Text | Destructive Button | On Confirm |
  | :--- | :--- | :--- | :--- |
  | **Close Tab** | *"Are you sure you want to close this tab?"* | *"Close tab"* | Kills foreground process (`HUP` → `TERM` → `KILL`), terminates shell (`HUP` → `TERM`, waits for exit), saves CWD to Closed Tabs if enabled, closes tab. |
  | **Close Window** (first busy tab found) | *"Are you sure you want to close all foreground processes before closing the window?"* | *"Close window"* | Terminates all tabs' shells (without adding to Closed Tabs) and closes window immediately. |
  | **Reset Terminal** (`Ctrl+Shift+K`) | *"Are you sure you want to reset the terminal?"* | *"Reset"* | Interrupts pending input and runs `reset\n`. |
  | **Reload Tab** (`Ctrl+Shift+R` / `Ctrl+F5`) | *"Are you sure you want to reload this tab?"* | *"Reload"* | Interrupts pending input and runs `reset;cd '<cwd>';clear\n`. |
- **Clean shell / program exit (`child_exited`):**
  - If the tab was explicitly terminated by the user (`killed == true`), the exit signal is ignored.
  - If a command was started via `-e`/`-x` (`program_string != ""`), the tab **stays open** so the user can inspect the command's output: `program_string` is cleared and an interactive shell is spawned in the tab's working directory.
  - Otherwise (interactive shell exited via `exit` or `Ctrl+D`), the tab closes automatically (closing the window if it was the last tab).

### 2.5 Closed Tabs History & Session Persistence
- **Closed Tabs history (in-memory, per-window):**
  - Enabled when `save-exited-tabs == true` (default).
  - Deduplicated MRU stack capped at **20** entries; re-closing a previously closed path promotes it to the top.
- **Session persistence across launches:**
  - Active only when **both** `remember-tabs == true` (default) **and** system privacy history is enabled (`history_is_enabled == true`).
  - Persists ordered `tabs` (shell working directories), `focused-tab` (active tab index), `tab-zooms` (per-tab `font_scale` strings), and global `zoom` (last active tab's `font_scale`).
  - Written on tab attach/detach/reorder, CWD change, zoom change, window focus-in, and window close (saved before tab teardown so closing a window preserves all tabs rather than overwriting with an empty list).
  - On first-window startup: non-existent saved directories are skipped and `focused-tab` is decremented accordingly; if all saved paths are missing, a single tab opens at the current directory (or Home if `tabs` was empty). Per-tab zoom values are clamped to `[0.25, 4.0]`.

### 2.6 Tab Bar Drag-and-Drop
- **Drop onto `+` New Tab button:** Accepts local `file://` URI lists (rejects non-local or invalid URIs during preload). Opens a new tab for each dropped folder (or for the parent folder of each dropped regular file).
- **Drop onto a tab in the tab bar:** Accepts local `file://` URIs and changes the active shell's working directory (`cd '<path>';clear\n`) if no foreground process is running.

---

## 3. Terminal Emulation & Shell Interaction

### 3.1 Shell Spawning & Environment
- Resolves the shell executable from the `shell` setting; if empty, uses the user's configured default shell.
- Falls back to `/` if the requested initial working directory is empty.
- Exports per-tab environment variables:
  - `TERM=xterm-256color` and `COLORTERM=truecolor` (standard 256-color + 24-bit RGB capability advertisement).
  - Unique per-tab identifier (`PANTHEON_TERMINAL_ID`, monotonically assigned string ID) for correlating background process notifications.
  - Shell integration hooks for command completion callbacks (§3.7).
- When launching with `-e` / `-x`, feeds `<program>\n` to the fresh shell on the next idle cycle without sending an interrupt first (allowing environment-modifying commands to run cleanly).

### 3.2 VT / ANSI Escape Sequence Contract
The terminal emulator implements a UTF-8, VT100/VT220/xterm-256color compatible state machine:

- **Control characters:**
  - `BEL` (`0x07`): triggers audible/event bell (§3.7).
  - `BS` (`0x08`): moves cursor left 1 column (non-destructive, clamps at left margin).
  - `HT` (`0x09`): advances cursor to next tab stop (default every 8 columns; configurable via `HTS` `ESC H` and `TBC` `CSI Ps g`).
  - `LF` (`0x0A`), `VT` (`0x0B`), `FF` (`0x0C`): moves cursor down 1 row, scrolling the scroll region up if at the bottom margin.
  - `CR` (`0x0D`): moves cursor to column 0.
  - `SO` (`0x0E`) / `SI` (`0x0F`) and `ESC ( 0` / `ESC ( B`: DEC Special Graphics line-drawing character set vs ASCII.
- **Cursor movement & editing (CSI):**
  - `CUU` (`CSI Ps A`), `CUD` (`CSI Ps B`), `CUF` (`CSI Ps C`), `CUB` (`CSI Ps D`), `CNL` (`CSI Ps E`), `CPL` (`CSI Ps F`), `CHA` (`CSI Ps G`), `CUP` (`CSI r;c H`), `HVP` (`CSI r;c f`), `VPA` (`CSI Ps d`).
  - Save/restore cursor & attributes: `DECSC` (`ESC 7`) / `DECRC` (`ESC 8`) and `CSI s` / `CSI u`.
  - Reverse index (`RI`, `ESC M`), index (`IND`, `ESC D`), next line (`NEL`, `ESC E`), full reset (`RIS`, `ESC c`).
  - Scroll region (`DECSTBM`, `CSI top;bottom r`), scroll up (`SU`, `CSI Ps S`), scroll down (`SD`, `CSI Ps T`).
  - Erase: `ED` (`CSI Ps J`: `0` cursor-to-end, `1` start-to-cursor, `2` entire screen, `3` clear scrollback buffer), `EL` (`CSI Ps K`: `0` cursor-to-EOL, `1` SOL-to-cursor, `2` entire line), `ECH` (`CSI Ps X`).
  - Insert/Delete: `ICH` (`CSI Ps @`), `DCH` (`CSI Ps P`), `IL` (`CSI Ps L`), `DL` (`CSI Ps M`), Insert Mode (`IRM`, `CSI 4 h/l`).
  - Cursor style (`DECSCUSR`, `CSI Ps SP q`): `0`/`1`/`2` block, `3`/`4` underline, `5`/`6` bar (I-beam), odd = blinking, even = steady; defaults to the `cursor-shape` setting (`Block`, `I-Beam`, or `Underline`).
- **SGR (Select Graphic Rendition, `CSI Ps ; … m`):**
  - Attributes: `0` reset all, `1` bold, `2` faint/dim, `3` italic, `4` underline (including `4:0`–`4:5` styled underline subparameters), `5` blink, `7` inverse/reverse video, `8` concealed/invisible, `9` strikethrough; off-codes `22` (normal intensity), `23` (not italic), `24` (not underlined), `25` (not blinking), `27` (not inverse), `28` (reveal), `29` (not strikethrough).
  - **16-color ANSI palette:** standard foreground `30`–`37`, background `40`–`47`, bright foreground `90`–`97`, bright background `100`–`107`, default foreground `39`, default background `49`. Maps directly to the active theme's 16 palette slots (§6.1).
  - **256-color indexed (`38;5;n` / `48;5;n`, plus colon form `38:5:n`):** indices `0–15` map to theme ANSI palette, `16–231` map to the standard 6×6×6 RGB color cube, `232–255` map to the 24-step grayscale ramp.
  - **24-bit Truecolor (`38;2;r;g;b` / `48;2;r;g;b`, plus colon form `38:2::r:g:b`):** renders exact RGB color independent of the 16-color palette.
- **DEC Private Modes (`CSI ? Pm h` / `CSI ? Pm l`):**
  | Mode | Name | Behavior |
  | :--- | :--- | :--- |
  | `?1h` / `?1l` | **DECCKM** (Application Cursor Keys) | When enabled, arrow keys emit `ESC O A/B/C/D` (SS3) instead of `ESC [ A/B/C/D` (CSI); `Home`/`End` emit `ESC O H/F`. |
  | `?6h` / `?6l` | **DECOM** (Origin Mode) | Homes cursor and constrains `CUP`/`CPR` coordinates to the active `DECSTBM` scroll margins. |
  | `?7h` / `?7l` | **DECAWM** (Auto-Wrap Mode) | Wraps output onto the next line upon reaching the right margin (enabled by default, using deferred pending-wrap semantics). |
  | `?25h` / `?25l` | **DECTCEM** (Cursor Visibility) | Shows or hides the terminal cursor. |
  | `?47h/l`, `?1047h/l`, `?1049h/l` | **Alternate Screen Buffer** | `?1049h` saves cursor state, switches to the alternate screen grid (no scrollback), and clears it; `?1049l` restores the primary screen grid and saved cursor. |
  | `?1000h/l`, `?1002h/l`, `?1003h/l`, `?1006h/l` | **Mouse Tracking & SGR Coordinates** | Forwards mouse button presses, drags, wheel events, and motion to the child application. Holding `Shift` bypasses mouse reporting for local text selection. |
  | `?1004h` / `?1004l` | **Focus Reporting** | Emits `ESC [ I` on terminal focus-in and `ESC [ O` on focus-out. |
  | `?2004h` / `?2004l` | **Bracketed Paste Mode** | Wraps pasted payloads in `ESC [ 200 ~` … `ESC [ 201 ~`. Any literal `ESC [ 201 ~` inside pasted text MUST be stripped or sanitized to prevent premature bracket breakout. |
- **Device Status Reports & Queries:**
  - `CSI 5 n` (Operating Status): terminal replies `CSI 0 n`.
  - `CSI 6 n` (Cursor Position Report, DSR/CPR): terminal replies `CSI <row>;<col> R` (1-based coordinates, relative to scroll region when Origin Mode is active).
  - `CSI c` / `CSI 0 c` (Primary DA) and `CSI > c` (Secondary DA): replies with VT220/xterm-compatible device attribute identification.
- **OSC (Operating System Command, terminated by `BEL` `0x07` or `ST` `ESC \`):**
  - `OSC 0 ; <title>` / `OSC 2 ; <title>`: sets the terminal's `window_title` property and emits `window_title_changed`. If a foreground process is active when the title changes, sets `tab_state = WORKING`.
  - `OSC 7 ; file://<host><path>`: reports shell working directory updates (complements OS-level CWD inspection).
  - `OSC 8 ; <params> ; <uri>`: attaches explicit clickable hyperlinks to rendered character spans (§8).
  - `OSC 10 ; ?` / `OSC 11 ; ?`: optional foreground/background color queries returning `rgb:rrrr/gggg/bbbb`.

### 3.3 Grid Resize & Reflow
- Terminal dimensions `(cols, rows)` are computed from the allocated viewport width (minus `18 px` total horizontal padding) and height divided by the current monospace cell `(char_width, char_height)`.
- Any resize (window resize, maximize/tile, or font zoom change) immediately notifies the child PTY/console stream of the new `(cols, rows)` and pixel dimensions (`TIOCSWINSZ` / `SIGWINCH` or platform resize event).
- Soft-wrapped logical lines reflow cleanly when column width changes; resizing marks `resized = true`, disabling `Copy Last Output` until a new command is entered.

### 3.4 Scrollback Buffer, Smooth Scrolling & Command Jump
- **Scrollback capacity:** Configured via `scrollback-lines` (default **`1000`** lines; `-1` for unlimited scrollback).
- **Smooth scrolling:** Pixel-unit scrolling (`scroll_unit_is_pixels = true`) with fallback line-step scrolling disabled so touchpads and high-resolution wheels scroll smoothly.
- **Scroll to Last Command (`Alt+U`):**
  - Pressing `Enter` records the current cursor row (`remembered_position`) and enables the `scroll-to-command` action.
  - Pressing `Alt+U` scrolls the viewport upward so the remembered command row sits near the top of the screen, then disables the action (one-shot until the next `Enter`). When disabled, `Alt+Up` is consumed if applicable; note that inside multiplexers (`tmux`), native scrollback jump has no effect.
- **Clear Screen (`Ctrl+Shift+L`):**
  - Ignored if a foreground process is active (avoids corrupting interactive TUIs).
  - When idle at the shell prompt, sends an interrupt (`SIGINT` / `Ctrl+C`) to clear any typed input, waits `10 ms`, and feeds `clear -x\n` (clears visible viewport while keeping scrollback intact).
- **Reset (`Ctrl+Shift+K`):**
  - Runs foreground-process confirmation (§2.4), then interrupts pending input, waits `10 ms`, and feeds `reset\n`.
- **Keyboard ergonomics:**
  - `Ctrl+Backspace` when no foreground process is active sends `ESC DEL` (`0x1b 0x7f`) to delete the preceding word at the shell prompt.
  - Mouse pointer automatically hides while typing (`pointer_autohide = true`) and reappears on pointer motion.

### 3.5 Debounced Content Monitoring
- Terminal output updates (`contents_changed`) are debounced with a **`100 ms`** quiet window (`CONTENTS_CHANGED_DELAY_MSEC`).
- Once output settles for `100 ms`, Terminal checks:
  1. Whether the shell's working directory changed → updates `current_working_directory`, triggers tab disambiguation, updates window title, and saves open tabs.
  2. Whether the foreground process PID changed → resolves its executable name and updates the window title.

### 3.6 Bell & Audible Event Alerts
- Controlled by `audible-bell` (default `false`; labeled **Event Alerts** in the Settings Popover).
- When enabled, receiving ASCII `BEL` (`0x07`) emits a system alert sound (subject to system Sound settings).

### 3.7 Background Command Completion & Attention Notifications
Each tab tracks a `TabState` state machine:

| State | Tab Icon | Tab Highlight | Meaning |
| :--- | :--- | :---: | :--- |
| `NONE` | *(none)* | No | Idle or active tab with no pending notification. |
| `WORKING` | *(none)* | No | Foreground process changed window title while running. |
| `COMPLETED` | `process-completed-symbolic` | No | Background command finished with exit status `0`. |
| `ERROR` | `process-error-symbolic` | No | Background command finished with non-zero exit status. |
| `ATTENTION` | `dialog-question-symbolic` | Yes (`needs_attention`) | Terminal explicitly requested user attention. |

- **Process Completion Hook (`ProcessFinished(terminal_id, command_text, exit_status)`):**
  - Interactive shells notify the Terminal instance upon command completion (upstream uses `PROMPT_COMMAND` in Bash, `precmd_functions` in Zsh, `fish_postexec` in Fish over session IPC; clean-room implementations may use equivalent IPC or OSC 133 shell-integration markers).
  - **Initial-prompt suppression:** The **very first** completion event per tab is always ignored (`init_complete` transitions `false → true`) so shell startup does not trigger a false notification.
  - **Tab badge update:**
    - `exit_status == 0` → `COMPLETED` (title: *"Process completed"*); `exit_status != 0` → `ERROR` (title: *"Process exited with errors"*).
    - If the terminal is in a **background tab** (`terminal != window.current_terminal`), its `tab_state` is set to `COMPLETED` or `ERROR`.
    - If it is the **active tab** and its state was `WORKING`, state resets to `NONE`.
  - **Desktop notification:**
    - Scheduled after a **`200 ms`** grace delay. If the Terminal window is still **unfocused / inactive** when the timer fires, a desktop notification is sent with the status title, `command_text` as the body, and the matching status icon.
    - Clicking the notification activates `app.process-finished(terminal_id)`: selects that tab in its owning window and raises/presents that window.
    - Switching to that tab while the window is active (or focusing the window while that tab is already selected) automatically **withdraws** the desktop notification and clears `tab_state` back to `NONE`.
- **Attention Request (`RequestAttention(terminal_id, message)`):**
  - If the tab is not selected OR its window is not active, sets `tab_state = ATTENTION` (displays icon + tab attention highlight).
  - If the window is not active, immediately posts a desktop notification titled *"Terminal needs your attention"* (optional `message` body, question icon, click focuses window & tab) and registers the same auto-withdrawal hooks on tab focus + window activation.

---

## 4. Selection, Clipboard & Unsafe Paste Protection

### 4.1 Text Selection Modes
- **Character range:** Primary-button click and drag selects characters across lines (automatically scrolls when dragging past the top/bottom viewport edge).
- **Word selection:** Double-click selects the word under the pointer; dragging extends selection by whole words.
- **Line selection:** Triple-click selects the entire logical (wrapped) line; dragging extends selection by whole lines.
- **Rectangular / block selection:** Holding `Ctrl` while dragging selects a column-aligned rectangle (when not clicking a link).
- **Select All:** `Ctrl+Shift+A` or Context Menu → *Select All* selects all text across the viewport and scrollback buffer.
- **Selection state side effect:** Changing selection dynamically enables or disables the `Copy` action.

### 4.2 Copy, Paste & Natural Copy/Paste Mode
- **Hardware-keycode independence:** Shortcuts for `C`, `V`, `K`, and `L` match by physical hardware keycode rather than solely layout-dependent keysym, preserving muscle memory across non-Latin keyboard layouts.
- **Natural Copy/Paste (`natural-copy-paste`, default `true`):**
  | Shortcut | Condition | Behavior |
  | :--- | :--- | :--- |
  | `Ctrl+Shift+C` | Selection active | Copies selected text to system clipboard. |
  | `Ctrl+C` | `natural-copy-paste == true` **AND** selection active | Copies selected text to system clipboard and consumes the key (does **not** send `SIGINT`). |
  | `Ctrl+C` | No selection (or `natural-copy-paste == false`) | Passes `ETX` (`0x03` / `SIGINT`) directly to the terminal process and marks command cancelled (`last_key_was_return = true`). |
  | `Ctrl+Shift+V` | Clipboard contains plain text | Runs **Unsafe Paste validation** (§4.4) and pastes into terminal. |
  | `Ctrl+V` | `natural-copy-paste == true` **AND** clipboard contains plain text | Runs **Unsafe Paste validation** (§4.4) and pastes into terminal (instead of sending literal `0x16`). |
  | **Middle-click** | Terminal mouse reporting inactive | Pastes PRIMARY selection text into the terminal. *(Clean-room requirement: honor Bracketed Paste `?2004h` and route through Unsafe Paste validation when `unsafe-paste-alert == true`.)* |
- **Link copy rule:** Keyboard copy only copies selected text; right-clicking an unselected hyperlink enables Context Menu → *Copy*, which copies that link URI directly to the clipboard.

### 4.3 Copy Last Output (`Alt+C`)
- Tracks the boundaries of the most recent shell command:
  - **Command start row:** Recorded on the first non-modifier printable key or `Up`/`Down` history key typed at an idle prompt (`last_key_was_return == true && !has_foreground_process()`), resetting `resized = false`.
  - **Command end row:** Updated on `Enter` (advancing if within 2 rows of the previous end row to accommodate password prompts).
- When `Alt+C` is pressed (or Context Menu → *Copy Last Output* is clicked), copies plain text from `remembered_command_start_row` through `current_cursor_row - 1` (including the command line and all output, omitting the new shell prompt line), appending a trailing newline.
- Automatically disabled when:
  - The terminal was resized since command start (`resized == true`),
  - No output lines exist between command start and current cursor row, or
  - Immediately after pressing `Enter` while the command is still running.

### 4.4 Unsafe Paste Protection
- Controlled by `unsafe-paste-alert` (default **`true`**).
- Invoked on every clipboard paste and on every non-URI drag-and-drop text paste onto the terminal canvas.
- Null or invalid UTF-8 text is silently discarded. If `unsafe-paste-alert == false`, text is pasted immediately.
- **Risk detection heuristics (all 3 checks run independently; all triggered reasons are accumulated):**
  1. **Multi-command / shell chaining:**
     - Triggers if the text contains an **embedded newline** (`\n` at index `0 <= i < byte_length - 1`; a single trailing `\n` at the end of a single-line command like `"ls\n"` does **not** trigger this rule), **OR** contains any of the shell operators `&`, `|`, or `;`.
     - Warning: *"The pasted text may contain multiple commands"*
  2. **Privilege escalation:**
     - Triggers if the text contains any of the substrings `"sudo "`, `"doas "`, `"run0 "`, `"pkexec "`, or `"su "` (trailing space prevents false positives such as `"suspend"`).
     - Warning: *"The pasted text may be trying to gain administrative access"*
  3. **Confirmation-skipping flags:**
     - Splits text on ASCII space (`" "`) and triggers if any token equals `-f`, `--force`, `-y`, `--yes`, `--assume-yes`, or `--interactive=never` (exact token matching prevents false positives such as `"--yellow"`).
     - Warning: *"The pasted text includes a command to skip warnings and confirmations"*
- **Confirmation dialog (`UnsafePasteDialog`):**
  - If zero rules matched → pastes immediately without interruption.
  - If one or more rules matched → presents a modal warning dialog transient for the window:
    - **Icon:** `dialog-warning`.
    - **Primary text:** All matched warning strings joined by `"\n\n"`.
    - **Secondary text:** *"Copying commands into Terminal can be dangerous. Be sure you understand what each part of the pasted text does before continuing."*
    - **Details disclosure:** Expandable text view showing the whitespace-trimmed `text_to_paste`.
    - **Checkbox:** *"Show paste protection warnings"* — live two-way bound to `unsafe-paste-alert`.
    - **Buttons:**
      - **"Don't Paste"** (`CANCEL`) — **default response** (pressing `Enter` or `Escape` safely cancels).
      - **"Paste Anyway"** (`ACCEPT`, destructive style) — pastes the original unmodified text (honoring Bracketed Paste mode if enabled).

### 4.5 Drag-and-Drop onto Terminal Canvas
- Dropped text is parsed as a URI list:
  - Each valid local `file://` URI is converted to its filesystem path, shell-quoted, suffixed with a single space (`'<path>' `), and fed directly to the terminal.
  - Any non-URI text payload falls back to **Unsafe Paste validation** (§4.4) before being pasted.

---

## 5. Inline Search (`Ctrl+Shift+F`)

### 5.1 Activation & Layout
- Activated by `Ctrl+Shift+F` or the HeaderBar `Find…` toggle button.
- Animates the HeaderBar's centered `title_stack` (`SLIDE_UP_DOWN`) to reveal `SearchToolbar` in place of the window title.
- **Toolbar controls (linked horizontal group, left-to-right):**
  1. **Search entry:** Expanding text field with placeholder `"Find"`, receives immediate keyboard focus on open.
  2. **Next result button** (`go-down-symbolic`): tooltip lists `Ctrl+Down`, `Ctrl+G`.
  3. **Previous result button** (`go-up-symbolic`): tooltip lists `Ctrl+Up`, `Ctrl+Shift+G`.
  4. **Cyclic search (wrap-around) toggle button:** Starts inactive (`false`) and insensitive (`false`) while query is empty.
     - Inactive: icon `media-playlist-repeat-disabled-symbolic`, tooltip `"Enable cyclic search"`.
     - Active: icon `media-playlist-repeat-symbolic`, tooltip `"Disable cyclic search"`.

### 5.2 Matching, Navigation & Highlighting Behavior
- **Live incremental search:** Every edit to the search entry immediately updates the search pattern and jumps to a match without waiting for `Enter`.
- **Empty query state:** When text is `""`, `Next`, `Previous`, and `Cyclic search` controls are disabled.
- **Matching rules (upstream baseline):**
  - Escapes regex metacharacters so user input matches **literal text** safely without regex syntax errors.
  - Always **case-insensitive** and **multiline** (`CASELESS | MULTILINE`).
  - *(Clean-room note: Upstream does not expose UI toggles for case sensitivity or regex mode, though it records a FIXME to add a search options menu. Clean-room implementations MUST default to literal case-insensitive search for 1:1 parity, and any optional case-sensitive or regex toggle must default to off.)*
- **Revision anchoring:**
  - Before recompiling the updated pattern, steps backward once (`previous_search`) so extending a query stays anchored on the currently highlighted match instead of skipping ahead.
  - When the query **shortens** (`new_length < last_search_term_length`), clears previous selection first so the revised query finds from the earliest match cleanly.
- **Highlighting & scrolling:** Matching occurrences are highlighted/selected in the terminal viewport, and the scrollback view scrolls automatically to keep the active match visible.
- **Wrap-around:** Before every `Next` or `Previous` jump, updates wrap-around mode from the cyclic search toggle button.
- **Keyboard & focus behavior while search is open:**
  - `Enter` (in search bar) → **Next result**; `Shift+Enter` → **Previous result**.
  - `Ctrl+G` / `Ctrl+Down` → **Next result**; `Ctrl+Shift+G` / `Ctrl+Up` → **Previous result** (these accelerators are registered **only** while the search bar is open and unregistered on close so they never conflict with CLI apps like `nano` or `vim`).
  - Clicking `Next`, `Previous`, or `Cyclic` returns keyboard focus to the search entry.
  - `Escape` (in search bar) or `Ctrl+Shift+F` closes the search bar, clears the query text, slides back to the window title, and restores keyboard focus to the active terminal.

---

## 6. Themes, Color Preferences & Settings Popover

### 6.1 Built-in Themes & 19-Color Palette Model
Each theme defines **19 colors**: 16 ANSI palette colors (`0–7` normal, `8–15` bright) plus **Background**, **Foreground**, and **Cursor** colors, along with a dark/light window chrome preference (`prefer-dark-style`).

- **Follow System Style (`follow-system-style`, default `false`):**
  - When enabled, hides the manual theme swatch row in the Settings Popover and dynamically switches between **Dark** (when OS prefers dark) and **Solarized Light** (when OS prefers light), updating window chrome to match.
- **Built-in presets and Custom default:**

| Slot / Role | High Contrast (`high-contrast`) | Solarized Light (`solarized-light`) | Dark (`dark`, default) | Custom Default (`custom` — Solarized Dark) |
| :--- | :--- | :--- | :--- | :--- |
| **Window Chrome** | Light | Light | Dark | Dark (`prefer-dark-style` user-editable) |
| **Background** | `#ffffff` | `#FDF6E3` | `#2E2E2E` | `#002B36` |
| **Foreground** | `#333333` | `#586e75` | `#a5a5a5` | `#93A1A1` |
| **Cursor** | `#839496` | `#839496` | `#839496` | `#839496` |
| **0 — Black** | `#073642` | `#073642` | `#073642` | `#073642` |
| **1 — Red** | `#dc322f` | `#dc322f` | `#dc322f` | `#dc322f` |
| **2 — Green** | `#859900` | `#859900` | `#859900` | `#859900` |
| **3 — Yellow** | `#b58900` | `#b58900` | `#b58900` | `#b58900` |
| **4 — Blue** | `#268bd2` | `#268bd2` | `#268bd2` | `#268bd2` |
| **5 — Magenta** | `#d33682` | `#d33682` | `#d33682` | `#d33682` |
| **6 — Cyan** | `#2aa198` | `#2aa198` | `#2aa198` | `#2aa198` |
| **7 — Light Gray** | `#eee8d5` | `#eee8d5` | `#eee8d5` | `#eee8d5` |
| **8 — Dark Gray** | `#002b36` | `#002b36` | `#5e5c64` | `#93a1a1` |
| **9 — Light Red** | `#dc322f` | `#dc322f` | `#dc322f` | `#dc322f` |
| **10 — Light Green** | `#586e75` | `#586e75` | `#586e75` | `#586e75` |
| **11 — Light Yellow** | `#657b83` | `#657b83` | `#657b83` | `#657b83` |
| **12 — Light Blue** | `#839496` | `#839496` | `#839496` | `#839496` |
| **13 — Light Magenta** | `#6c71c4` | `#6c71c4` | `#6c71c4` | `#6c71c4` |
| **14 — Light Cyan** | `#93a1a1` | `#93a1a1` | `#93a1a1` | `#93a1a1` |
| **15 — White** | `#fdf6e3` | `#fdf6e3` | `#fdf6e3` | `#fdf6e3` |

- **Color validation & recovery:** Accepts hex (`#rgb`, `#rrggbb`, `#rrrgggbbb`, `#rrrrggggbbbb`), `rgb(r,g,b)`, or `rgba(r,g,b,a)`. Any invalid slot in a custom palette is automatically replaced with the corresponding slot from `dark` or `solarized-light` (matching `prefer-dark-style`) and written back cleanly.

### 6.2 Settings Popover (`open-menu-symbolic`)
Displayed from the HeaderBar Settings button, top to bottom:
1. **Zoom controls** (linked 3-button homogeneous row):
   - **Zoom Out** (`zoom-out-symbolic`, tooltip lists zoom-out shortcuts).
   - **Default Zoom** (live percentage label, e.g., `100%`, resets zoom to `1.0`).
   - **Zoom In** (`zoom-in-symbolic`, tooltip lists zoom-in shortcuts).
2. *(Separator)*
3. **Theme section:**
   - **Follow System Style** toggle switch.
   - Collapsible row of 4 circular color-swatch radio buttons (revealed when `Follow System Style` is OFF): **High Contrast**, **Solarized Light**, **Dark**, and **Custom** (`+` icon when unselected, checkmark when selected; selecting or clicking Custom while already active closes the popover and opens **Color Preferences**).
4. *(Separator)*
5. **Behavior switches (each with title + descriptive subtitle):**
   - **Natural Copy/Paste** — *"Shortcuts don’t require Shift; may interfere with CLI apps"*
   - **Unsafe Paste Alert** — *"Warn when pasted text contains multiple or administrative commands"*
   - **Event Alerts** — *"Notify for invalid input or multiple possible completions (subject to System Settings → Sound)"*
   - **Auto-hide Tab Bar** — *"Hide the tab bar when there is only one tab"*

### 6.3 Color Preferences Dialog
- Non-resizable transient window (`hide_on_close = true`), title **"Color Preferences"**. Opening it sets `theme = "custom"`.
- **Controls:**
  - **Window style:** Light / Dark mode switch (`display-brightness-symbolic` / `weather-clear-night-symbolic`, bound to `prefer-dark-style`).
  - **Color Palette** section title + **Reset to default** button (`edit-clear-all-symbolic`, resets `palette`, `background`, `foreground`, and `cursor-color` to schema defaults).
  - **Background**, **Foreground**, and **Cursor** color pickers.
  - **Live WCAG 2.0 contrast ratio badge** bracketed (`┐` / `┘` in LTR, `┌` / `└` in RTL) beside Background and Foreground:
    - Ratio `< 3.0`: `dialog-warning` icon, tooltip *"Contrast is very low"*.
    - `3.0 <= ratio < 4.5`: `dialog-warning` icon, tooltip *"Contrast is low"*.
    - `4.5 <= ratio < 7.0`: `process-completed` icon, tooltip *"Contrast is good"*.
    - `ratio >= 7.0`: `process-completed` icon, tooltip *"Contrast is high"*.
  - **16 ANSI Color Pickers** arranged in 8 paired rows: Black / Gray, Red / Light Red, Green / Light Green, Yellow / Light Yellow, Blue / Light Blue, Magenta / Light Magenta, Cyan / Light Cyan, Light Gray / White.
  - **Close** button.
- All color edits apply live to every open terminal tab and update the Custom swatch button preview immediately.

---

## 7. Typography & Font Zoom

### 7.1 Font Selection
- Uses the `font` setting (`"[Font Name] [Style] [Size]"`). When empty (default), tracks the system monospace font (`monospace-font-name`) live and updates all open tabs immediately on change.

### 7.2 Per-Tab Zoom & Zoom Overlay
- **Range:** `[0.25, 4.0]` (25%–400%), default **`1.0`** (100%), step **`±0.1`** (±10%).
- **Triggers:**
  - Keyboard: `Ctrl++` / `Ctrl+=` / `Ctrl+KP_Add` (zoom in), `Ctrl+-` / `Ctrl+KP_Subtract` (zoom out), `Ctrl+0` / `Ctrl+KP_0` (reset to 100%).
  - Pointer: `Ctrl + Vertical Scroll` (accumulates scroll delta while terminal has focus; triggers one step per `±0.5` accumulated delta, resets accumulator on scroll end).
  - UI: Settings Popover zoom buttons.
- **Transient Zoom Overlay:**
  - Every `font_scale` change displays a floating overlay bar reading `"Zoom: <N>%"` for **`1500 ms`**.
  - Repeated zoom steps reset the `1500 ms` timer.
  - Switching tabs immediately hides the overlay.
- **Persistence:** Changing zoom immediately persists both the global default `zoom` (for future windows) and per-tab `tab-zooms`.

---

## 8. URL / Hyperlink Detection & Opening

### 8.1 Link Recognition
In addition to explicit `OSC 8` hyperlinks, the terminal scans visible text with 5 URL/address matchers:
1. **Explicit-scheme URIs:** `http://`, `https://`, `ftp://`, `ftps://`, `sftp://`, `file:///`, `ssh://`, `git://`, `git+ssh://`, `svn://`, `svn+ssh://`, `bzr://`, `bzr+ssh://`, `hg://`, `smb://`, `nfs://`, `rsync://`, `ldap://`, `ldaps://`, `irc://`, `webcal://`, `telnet://`, `rlogin://`, `news://`, `nntp://`, `mailto://`, `magnet://` — supporting optional `user[:pass]@`, hostname, optional `:port`, and balanced-parenthesis URL paths while excluding trailing sentence punctuation (`] ' . } > ) , "`).
2. **Schemeless web/FTP addresses:** `www*.<host>[:port][/path]` and `ftp*.<host>[:port][/path]`.
3. **VoIP/SIP URIs:** `callto:`, `h323:`, `sip:` followed by `user[:port/param]@host`.
4. **Email addresses:** Optional `mailto:` followed by `user@host.domain`.
5. **Reference URIs:** `news:`, `man:`, and `info:` followed by resource identifier.

### 8.2 Hover & Activation Behavior
- **Hover feedback:** Hovering over any matched link changes the cursor to `"pointer"` (hand) and underlines the matched span.
- **Click-to-open (`Ctrl + Left-Click`):**
  - Opens the hovered link in its default application **only when**:
    1. `Ctrl` is held,
    2. No text selection is active, AND
    3. The terminal already had keyboard focus before the pointer entered (`allow_hyperlink` focus-in guard prevents accidentally opening a link when `Ctrl`-clicking an unfocused Terminal window).
- **"Show in \<Default App\>" (`Ctrl+Shift+E` / Context Menu):**
  - Target URI resolution order:
    1. Hovered/right-clicked `link_uri` (if no `://` is present, prepends `"http://"`),
    2. Currently selected text (if a selection exists),
    3. Current shell working directory formatted as a `file://` URI.
  - Default application lookup order: URI scheme handler → MIME type guessed from filename → file content-type query.
  - The menu label dynamically reads **"Show in \<App Display Name\>"** (falling back to **"Show in Default application"**) and is disabled if no handler exists.

---

## 9. Context Menus

### 9.1 Terminal Canvas Context Menu
- **Triggers:** Right-click, touch long-press, or keyboard `Menu` key (anchored at the active cursor cell `(col * char_width, (row - vadj) * char_height)`).
- **Foreground-process pass-through:** When a foreground process is active (`has_foreground_process() == true`), secondary-click gestures are **declined** so interactive TUI programs (e.g., `vim`, `tmux`, `htop`) can handle right-click natively.
- **Menu items & dynamic sensitivity:**
  1. **Show in \<Default App\>** (`Ctrl+Shift+E`) — enabled when a default handler exists for the hovered link, selection, or CWD.
  2. *(Separator)*
  3. **Copy** (`Ctrl+Shift+C`) — enabled when text is selected **or** when right-clicked on a hyperlink.
  4. **Copy Last Output** (`Alt+C`) — enabled when not resized and last command output is non-empty.
  5. **Paste** (`Ctrl+Shift+V`) — enabled when clipboard contains plain text.
  6. **Select All** (`Ctrl+Shift+A`) — always enabled.
  7. *(Separator)*
  8. **Clear Screen** (`Ctrl+Shift+L`) — always enabled (no-op if busy).
  9. **Reset** (`Ctrl+Shift+K`) — always enabled (prompts if busy).

### 9.2 Tab Context Menu
- **Trigger:** Right-click on any tab in the tab bar (targets the clicked tab rather than the active tab).
- **Menu items & dynamic sensitivity:**
  1. **Open in New Window** — enabled when `n_pages > 1`.
  2. **Duplicate Tab** — always enabled (inserts adjacent to clicked tab).
  3. *(Separator)*
  4. **Close Tabs to the Right** — enabled when clicked tab is not the rightmost tab.
  5. **Close Other Tabs** — enabled when `n_pages > 1`.
  6. **Close Tab** — always enabled.
  7. *(Separator)*
  8. **Reload** — always enabled.

---

## 10. Configuration & Persisted State Reference

### 10.1 User Settings (`settings`)
| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `theme` | `string` | `"dark"` | Active preset: `"dark"`, `"solarized-light"`, `"high-contrast"`, or `"custom"`. |
| `follow-system-style` | `bool` | `false` | Overrides manual theme; auto-switches between `"dark"` and `"solarized-light"` with OS style. |
| `prefer-dark-style` | `bool` | `true` | Window chrome dark/light preference (synced on preset change; editable for `"custom"`). |
| `background` | `string` | `"#002B36"` | Custom theme background color (`#hex`, `rgb()`, or `rgba()`). |
| `foreground` | `string` | `"#93A1A1"` | Custom theme foreground color. |
| `cursor-color` | `string` | `"#839496"` | Custom theme cursor color. |
| `palette` | `string` | 16 colon-separated Solarized Dark colors | Custom 16-color ANSI palette. |
| `cursor-shape` | `enum` | `"Block"` | Default cursor shape: `"Block"` (`0`), `"I-Beam"` (`1`), or `"Underline"` (`2`). |
| `font` | `string` | `""` | Custom font string (`"[Name] [Style] [Size]"`). Empty = follow system monospace font. |
| `scrollback-lines` | `int` | `1000` | Scrollback history depth (`-1` = unlimited). |
| `shell` | `string` | `""` | Custom shell binary path. Empty = user's default shell. |
| `tab-bar-behavior` | `enum` | `'Always Show Tabs'` (`0`) | `0` = Always Show Tabs, `1` = Hide When Single Tab. |
| `follow-last-tab` | `bool` | `false` | When `true`, New Tab opens at active tab's CWD instead of Home. |
| `remember-tabs` | `bool` | `true` | Persist and restore open tabs across sessions (subject to system privacy history setting). |
| `save-exited-tabs` | `bool` | `true` | Keep closed tab directories in the Closed Tabs restore menu (up to 20). |
| `alt-changes-tab` | `bool` | `true` | Enable `Alt+1`..`9` tab switching and `Alt+0` tab number hints. |
| `natural-copy-paste` | `bool` | `true` | Allow `Ctrl+C` (when text selected) and `Ctrl+V` without `Shift`. |
| `unsafe-paste-alert` | `bool` | `true` | Show confirmation dialog on multi-command, elevated, or force-flag pastes. |
| `audible-bell` | `bool` | `false` | Enable audible event alerts on terminal `BEL`. |

### 10.2 Saved Session State (`saved-state`)
| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `window-width` | `int` | `1024` | Most recent first-window width. |
| `window-height` | `int` | `700` | Most recent first-window height. |
| `is-maximized` | `bool` | `false` | Most recent first-window maximized state. |
| `tabs` | `string[]` | `[]` | Ordered list of working directories from the last active window. |
| `focused-tab` | `int` | `-1` | Active tab index in `tabs`. |
| `zoom` | `double` | `1.0` | Default font scale (`[0.25, 4.0]`) for newly created windows. |
| `tab-zooms` | `string[]` | `[]` | Per-tab font scale values corresponding to `tabs`. |

---

## 11. Complete Keyboard Shortcuts Table

| Category | Shortcut | Action | Conditions / Notes |
| :--- | :--- | :--- | :--- |
| **Application & Window** | `Ctrl+Shift+N` | New Window | Opens at active tab's working directory. |
| | `Ctrl+Shift+Q` | Quit | Closes all Terminal windows (prompts if busy). |
| | `F11` | Toggle Fullscreen | Switches headerbar to close-only + Exit FullScreen button. |
| **Tabs** | `Ctrl+Shift+T` | New Tab | Opens Home (or active CWD if `follow-last-tab == true`). |
| | `Ctrl+Shift+W` | Close Tab | Prompts if foreground process active; last tab closes window. |
| | `Ctrl+Shift+D` | Duplicate Tab | Opens new tab at active tab's CWD. |
| | `Ctrl+Shift+R`, `Ctrl+F5` | Reload Tab | Prompts if busy; runs `reset;cd '<cwd>';clear`. |
| | `Ctrl+Tab`, `Ctrl+Page_Down` | Next Tab | Wraps from last tab to first. |
| | `Ctrl+Shift+Tab`, `Ctrl+Page_Up` | Previous Tab | Wraps from first tab to last. |
| | `Ctrl+Alt+Right` | Move Tab Right | Reorders active tab forward. |
| | `Ctrl+Alt+Left` | Move Tab Left | Reorders active tab backward. |
| | `Alt+1` – `Alt+8` | Switch to Tab 1–8 | Requires `alt-changes-tab == true`. |
| | `Alt+9` | Switch to Last Tab | Requires `alt-changes-tab == true`. |
| | `Alt+0`, `Alt+KP_0`, Hold `Left Alt` | Show Tab Numbers | Temporarily prefixes tab titles with `(1) `, `(2) `, … |
| **Clipboard & Selection** | `Ctrl+Shift+C` | Copy | Copies selection (hardware keycode matched). |
| | `Ctrl+C` | Natural Copy / Interrupt | Copies if `natural-copy-paste == true` **and** text is selected; otherwise sends `SIGINT` (`0x03`). |
| | `Ctrl+Shift+V` | Paste | Validated by Unsafe Paste protection if enabled. |
| | `Ctrl+V` | Natural Paste | Pastes if `natural-copy-paste == true` and clipboard has text. |
| | `Alt+C` | Copy Last Output | Copies last command + output (disabled after resize or if empty). |
| | `Ctrl+Shift+A` | Select All | Selects entire scrollback + visible viewport. |
| **Terminal Control** | `Ctrl+Shift+L` | Clear Screen | Idle shell only; interrupts input and runs `clear -x`. |
| | `Ctrl+Shift+K` | Reset Terminal | Prompts if busy; interrupts input and runs `reset`. |
| | `Alt+U` | Scroll to Last Command | Scrolls back to cursor row of last `Enter` (one-shot). |
| | `Ctrl+Backspace` | Delete Previous Word | Idle shell only; sends `ESC DEL` (`0x1b 0x7f`). |
| | `Ctrl+Shift+E` | Show in Default App | Opens hovered link, selected text, or CWD in default app. |
| | `Menu` | Open Context Menu | Opens canvas context menu at current cursor cell (idle shell). |
| **Inline Search** | `Ctrl+Shift+F` | Toggle Find Bar | Slides SearchToolbar in/out of HeaderBar. |
| | `Enter` *(in Find bar)* | Next Match | — |
| | `Shift+Enter` *(in Find bar)* | Previous Match | — |
| | `Ctrl+G`, `Ctrl+Down` | Next Match | Active only while Find bar is open. |
| | `Ctrl+Shift+G`, `Ctrl+Up` | Previous Match | Active only while Find bar is open. |
| | `Escape` *(in Find bar)* | Close Find Bar | Clears search and returns focus to terminal. |
| **Zoom** | `Ctrl++`, `Ctrl+=`, `Ctrl+KP_Add` | Zoom In (`+10%`) | Clamped to `400%`; shows Zoom Overlay for `1.5 s`. |
| | `Ctrl+-`, `Ctrl+KP_Subtract` | Zoom Out (`-10%`) | Clamped to `25%`; shows Zoom Overlay for `1.5 s`. |
| | `Ctrl+0`, `Ctrl+KP_0` | Reset Zoom (`100%`) | Shows Zoom Overlay for `1.5 s`. |
| | `Ctrl + Scroll Up/Down` | Zoom In / Out | Accumulates vertical delta; steps at `±0.5`. |
