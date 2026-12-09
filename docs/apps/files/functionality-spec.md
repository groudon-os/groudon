# elementary OS 8 Files — Clean-Room Functionality Specification

This specification documents the complete user-facing behavior, interaction rules, state machines, views, menus, keyboard shortcuts, drag-and-drop semantics, and edge cases of the elementary OS 8 **Files** file manager (`io.elementary.files`), written in an implementation-independent form suitable for clean-room reimplementation.

---

## 1. Application & Window Lifecycle

### 1.1 Single-Instance Model & Command-Line Invocation
- Files operates as a single-instance desktop application. Launching it again forwards arguments to the existing primary instance.
- **Window cap:** Up to **25** concurrent top-level windows are permitted; attempting to exceed this limit prints an error and exits with failure.
- **Administrative restriction:** Running directly as root without an explicit elevated session (`PKEXEC_UID`) is rejected with an error instructing use of the policy-kit launcher. When running as administrator:
  - Tab titles and tooltips append ` (as Administrator)`.
  - Tab session persistence (save and restore) is disabled.
  - Per-folder sort metadata writes are skipped.
  - The Trash sidebar item, Network sidebar section, and bottom Connect Server bar are hidden.
  - Deleting items bypasses Trash and permanently deletes them.
- **Command-line flags:**
  - `--version`: prints application version and exits.
  - `-t` / `--tab`: opens passed URIs as tabs (default behavior; retained for compatibility).
  - `-n` / `--new-window`: opens a new window instead of reusing the active window.
  - `-q` / `--quit`: requests graceful shutdown of the running instance; cannot be combined with URI arguments.
  - `-d` / `--debug`: enables debug logging on the primary instance.
  - `[URI…]`: zero or more file paths or URIs. Paths are resolved against the invoking working directory and sanitized.
    - When opening URIs in an **existing** window, duplicate tabs already displaying the same location are focused instead of opened again (if the URI is a regular file in an already-open folder tab, that tab is focused and the file is selected).
    - When opening a URI that points to a regular file, its parent directory is opened and the file is initially selected.
    - When invoked with no URIs and no tabs are restored, a single tab opens at the user's real Home directory.

### 1.2 Window Layout & Geometry Persistence
- **Minimum size:** `500 × 300` px. **Default size:** `1000 × 680` px.
- **Structure (top to bottom):**
  1. **HeaderBar (CSD):**
     - Start (left in LTR): Back button (with history menu), Forward button (with history menu), View Switcher (3-way segmented radio toggle: Grid / List / Columns, with trailing spacing), LocationBar (expands to fill available width, plus animated Admin Warning icon when browsing `admin://`).
     - End (right in LTR): Application Menu button (`open-menu` icon) opening the `AppMenu` popover.
  2. **Horizontal Split Pane:**
     - Left pane: Collapsible/resizable **Sidebar** (default width `191 px`, minimum `96 px`; persisted and bound live for the first window).
     - Right pane: **Tab Bar** (always visible, non-expanding tabs, inverted style, leading `+` New Tab button, trailing Closed Tabs history menu button) stacked above the **Tab View** hosting the active directory view and its floating **Overlay Status Bar**.
- **Persistence (first window only):** On close/quit, saves sidebar width (clamped to `>= minimum-sidebar-width`), window state (`normal` vs `maximized`; fullscreen saves as `maximized`), and window `(width, height)` when neither maximized nor tiled.
- **Color scheme:** Follows the system dark/light preference dynamically; switching clears cached emblems.
- **Rate-limiting:** Opening new windows via `Ctrl+N` is debounced by `500 ms` to prevent key-repeat storms.
- **Iconification safeguard:** Minimizing the window cancels any active LocationBar search or edit session to prevent focus/grab freezes on restore.

### 1.3 Multi-Tab State Machine

Each tab owns an independent `ViewContainer` containing:
- Its own **View Mode** (`Icon Grid`, `List`, or `Miller Columns`).
- Its own **Location** (`root URI`, plus `tip URI` in Miller Columns mode).
- Its own **Back/Forward History Stack** (independent per tab).
- Its own **Selection**, **Loading State** (reflected by a tab loading indicator), and **Overlay Status Bar**.

#### Tab Operations
| Operation | Trigger | Behavior |
| :--- | :--- | :--- |
| **New Tab** | `Ctrl+T` or `+` button on Tab Bar | Opens Home directory in the current preferred/default view mode and activates the new tab. |
| **Duplicate Tab** | `Ctrl+Shift+K` or Tab context menu → *Duplicate Tab* | Opens a new tab at the tab's current location using the tab's current view mode (does not copy history stack). |
| **Close Tab** | `Ctrl+W`, middle-click tab, tab close button, or Tab menu → *Close Tab* | Records the tab's URI into the window's **Closed Tabs** history menu (deduplicated), cancels async work, closes the view, and removes the tab. If it was the **last tab** in the window, a fresh tab at Home is automatically opened (the window does not close). |
| **Close Tabs to the Right** | Tab menu → *Close Tabs to the Right* (RTL: *to the Left*) | Closes all tabs with index `> clicked_tab_index`. Disabled on the rightmost tab. |
| **Close Other Tabs** | Tab menu → *Close Other Tabs* | Closes every tab except the clicked tab. Disabled when only 1 tab exists. |
| **Restore Closed Tab** | Closed Tabs menu button (clock icon on tab bar end) → pick entry | Reopens the URI in a new tab using the preferred view mode and removes that entry from the Closed Tabs menu (hides menu model when empty). |
| **Switch Tabs** | Click tab, `Ctrl+Tab` / `Ctrl+Page_Down` (Next), `Ctrl+Shift+Tab` / `Ctrl+Page_Up` (Previous) | Updates window title, headerbar Back/Forward menus, LocationBar path, View Switcher active state, Sidebar highlight, and persists `active-tab-position`. Activates the tab's view **without** animated scrolling. |
| **Move Tab to New Window** | `Ctrl+Alt+N`, Tab menu → *Open in New Window*, or dragging a tab out of the tab bar | Creates a new window at the tab's location and view mode, then removes the tab from the source window. |
| **Drag Tab Between Windows** | Drag tab from one window's tab bar to another | Re-parents the `ViewContainer` to the destination window, reconnects signals, updates LocationBar/Sidebar, and refreshes the directory. |

#### Tab Naming & Disambiguation
- **Special locations:** Root of a protocol (`""` or `"/"`) uses the protocol display name (e.g., `File System`, `Trash`, `Recent`, `Network`, `SMB`, `SFTP`, etc.); the user's Home directory uses `Home`; invalid locations show `----`.
- **Standard folders:** Default tab label is the folder's **basename**; the tooltip shows the full unescaped path.
- **Same-basename disambiguation:** Whenever any tab finishes loading or changes its name, all tabs in the window are compared pairwise. If two tabs share the same basename but have different full paths, parent path segments are prepended one level at a time until both tab labels become distinct (e.g., `a/src` and `b/src`, capped at a safe depth). If paths match but schemes differ, the full URI is shown.

#### Session Persistence & Restoration
- Enabled only on the first window when `restore-tabs == true`, system privacy setting `remember-history == true`, and not running as administrator.
- Saved as an ordered array of `(view_mode, root_uri, tip_uri)` plus `active-tab-position`. Unloadable tabs (e.g., deleted or permission-denied folders) are excluded from saving.
- On startup, each valid saved entry is asynchronously queried; nonexistent locations are skipped. For Miller Columns tabs where `tip_uri != root_uri`, columns are expanded step-by-step from `root_uri` toward `tip_uri` (if `tip_uri` no longer exists, walks upward to the nearest existing ancestor down to `root_uri`; if `root_uri` no longer exists, the tab is discarded).
- Headerbar updates and tab-change saves are suppressed while `restoring_tabs > 0`.

#### External State Reactions
- **Mount removed:** For every open tab whose current location equals or is inside the removed mount root: if it is the active tab, it navigates back to Home; if it is a background tab, it is automatically closed.
- **Active folder deleted:** If the folder currently shown by a tab is deleted, the tab attempts `Go Up`; if no browsable parent exists, the tab is closed.

---

## 2. Navigation, History, LocationBar & Search

### 2.1 Back / Forward History Stack
- Each tab maintains two stacks (`back_stack`, `forward_stack`) and a `current_uri`.
- **Recording:**
  - Navigating to a new loadable URI pushes the previous `current_uri` onto `back_stack` and clears `forward_stack`.
  - Navigating to an **unloadable** location (missing folder, permission denied, network error) still pushes the previous valid `current_uri` onto `back_stack` and sets `current_uri = null`, so clicking **Back** reliably returns to the last working folder (Forward is disabled while on an unloadable location).
  - Reloading the same URI or moving via Back/Forward does not corrupt stacks.
- **Back (`Alt+Left` in LTR, `Alt+Right` in RTL, `XF86Back`, Mouse Button 6 or 8):**
  - Pops `n` entries (default `1`) from `back_stack`, pushing the previous `current_uri` onto `forward_stack`, and opens the target URI.
  - Selects the folder being navigated away from if it is a child of the destination folder.
- **Forward (`Alt+Right` in LTR, `Alt+Left` in RTL, `XF86Forward`, Mouse Button 7 or 9):**
  - Pops `n` entries (default `1`) from `forward_stack`, pushing `current_uri` onto `back_stack`, and opens the target URI.
- **History Dropdown Menus:**
  - Right-clicking or long-pressing (`300 ms`) the Back or Forward headerbar button opens a menu listing up to the **10** most recent entries in that stack (formatted as sanitized human-readable paths). Selecting entry `k` jumps `k` steps directly in that direction.

### 2.2 Go Up & Quick-Go Shortcuts
- **Go Up (`Alt+Up`):** Navigates to the current directory's parent (using `directory.get_parent()` or path-based parent construction for virtual/GVFS schemes) and selects the previous directory upon load. Non-browsable scheme roots (e.g., bare `ftp://`, `sftp://`) stay at the current path; `smb://` ensures a trailing slash.
- **Quick-Go shortcuts:**
  - `Alt+Home`: Home directory
  - `Alt+R`: Recent (`recent://`)
  - `Alt+T`: Trash (`trash://`)
  - `Alt+/`: Filesystem root (`file:///`)
  - `Alt+N`: Entire Network (`network://`)
  - `Alt+C`: Opens the **Connect Server…** dialog

### 2.3 LocationBar / PathBar State Machine

The LocationBar has three mutually exclusive modes: **Breadcrumb Mode** (unfocused), **Path Entry (Navigate) Mode** (focused with a path), and **Search Mode** (focused with a search query).

```
                 click empty space / Ctrl+L
[Breadcrumb Mode] ────────────────────────► [Path Entry Mode]
        ▲                                      │         ▲
        │ Escape / Ctrl+Down / focus-out       │ no '/'  │ contains '/' or ':'
        │ / Enter (navigates)                  │ or ':'  │ or Ctrl+L
        │                                      ▼         │
        └───────── Escape / select result ─ [Search Mode]
                 ▲
                 └─ Ctrl+F or typing printable non-space char in view
```

#### Breadcrumb Mode (Unfocused)
- **Visual representation:** Splits the sanitized URI into a leading protocol/root crumb followed by path segments separated by chevron arrows.
- **Special icons & path compression:**
  - Protocol schemes (`afp`, `dav`, `davs`, `ftp`, `sftp`, `mtp`, `gphoto2`, `afc`, `network`, `smb`, `trash`, `recent`) replace the leading crumb with a symbolic icon and friendly label.
  - XDG special folders (Music, Pictures, Videos, Downloads, Documents, Templates, Public), Home, `/media`, `/`, and mounted volumes substitute matching icons and hide ancestor crumbs preceding the matched root (e.g., `/home/alice/Documents/Work` displays `[Home icon] › [Documents icon] Documents › Work`, hiding `/` and `home`).
- **Home-directory special rule:** When viewing the user's exact Home directory (and the window has focus), breadcrumbs are hidden and the bar shows the subtle placeholder `"Search or Type Path"`.
- **Responsive truncation:** Always preserves space on the right for the editable click target (`>= 16 px`) and secondary icon (`32 px`). When total natural breadcrumb width exceeds available space:
  - The first visible crumb is never shrunk.
  - Intermediate crumbs shrink proportionally down to `12 px` minimum (middle-ellipsized).
  - Only if space is still insufficient does the last (current) crumb shrink, keeping at least `48 px` (`4 × 12 px`).
- **Animations:** Navigating deeper slides new crumbs in (`200 ms` ease-out cubic); navigating shallower slides removed crumbs out (respects system animations-enabled setting).
- **Secondary action icon:** Displays a Refresh icon (`Reload this folder`, tooltip `F5` / `Ctrl+R`); clicking it reloads the current folder and sidebar.
- **Admin warning indicator:** Reveals a warning icon next to the LocationBar whenever the displayed path starts with `admin:/` (`"Caution. Administrative rights will be granted after successful authentication"`).
- **Hover behavior:** Hovering a crumb sets the default pointer cursor and shows tooltip `"Go to <name>"`; hovering empty space sets the text I-beam cursor and shows tooltip `"Search or Type Path"`.
- **Click behavior on a crumb:**
  - **Left-click (release):** Navigates to that crumb's path.
  - **Middle-click:** Opens that crumb's path in a **New Tab**.
  - **Right-click:** Highlights the crumb and opens a context menu:
    1. *Open in New Tab*
    2. *Open in New Window*
    3. Separator
    4. *Open with* submenu (installed apps registered for `inode/directory` excluding Files itself, plus *Open in Other Application…*)
    5. Separator + alphabetical list of all **sibling subdirectories** at the same level as the clicked crumb (clicking any sibling navigates directly to it).
- **Click behavior on empty space (or anywhere when in Home with hidden crumbs):** Focuses the entry and enters **Path Entry Mode** with the current path pre-filled and cursor at the end.

#### Path Entry (Navigate) Mode
- **Entry:** Triggered by `Ctrl+L` or clicking empty space in the LocationBar. Pre-fills the current path (omitting `file://` for local paths), shows the secondary Navigate (`go-jump-symbolic`) icon with tooltip `"Navigate to <text>"`, and hides breadcrumbs.
- **Path sanitization & relative path resolution:**
  - Supports absolute paths (`/etc`), tilde expansion (`~`, `~/Downloads`, `/~`), relative paths (`.`, `..`, `../sibling`, `subdir`), URI schemes (`sftp://`, `smb://`, `trash://`, `recent://`, `admin://`, etc.), `ssh:` auto-aliasing to `sftp:`, and collapsing duplicate slashes (`//` → `/`).
  - Trailing whitespace is stripped. Non-browsable bare schemes (e.g., `ftp:///` with no host) resolve to empty and are ignored.
- **Inline directory auto-completion:**
  - Triggered whenever the typed text contains `/` and has characters after the last `/` (disabled for `admin:/`).
  - Enumerates the parent directory asynchronously and matches **directories only**, case-insensitively by prefix.
  - Single match: displays the remaining characters as inline ghost placeholder text immediately after the typed text.
  - Multiple matches: displays the **longest common character prefix** of all matching directories.
  - Pressing `Tab` (or `KP_Tab`) accepts the ghost completion into the entry text.
- **Keyboard controls in Path Entry Mode:**
  - `Enter` / `KP_Enter` or clicking the Navigate icon: sanitizes and navigates to the entered path, then exits edit mode.
  - `Tab`: appends inline completion text.
  - `Ctrl+Up`: strips the last path segment from the typed text (moves up one level in the entry without navigating yet).
  - `Ctrl+Down` or `Escape`: cancels editing and returns focus to the directory view, restoring breadcrumbs.
  - **Focus loss:** Debounced by `10 ms` (to ignore transient focus drops during keyboard layout switches). Preserves text if the user merely opens the entry's right-click context menu or switches to another window; otherwise resets and restores breadcrumbs.
- **Mode switching:** Deleting all text or editing text so it no longer contains `/` or `:` automatically switches to **Search Mode**.

#### Inline Search Mode & Live Popover Filtering
- **Entry:**
  - `Ctrl+F` (starts with empty term and `"Search or Type Path"` placeholder).
  - Typing any **printable, non-whitespace character** while a directory view has focus and is not renaming or frozen (seeds the search entry with that character).
  - Deleting or typing non-path text while in Path Entry Mode.
- **Visual indicators:** Primary icon becomes a magnifying glass (`edit-find-symbolic`); secondary icon shows a spinning working indicator (`"Searching…"`) while searching and hides when idle.
- **Mode switching back to Path Entry:** Typing `/` or `:` immediately cancels search and switches to Path Entry Mode preserving the typed text. Pressing `Ctrl+L` cancels search, fills the current directory path, and enters Path Entry Mode.
- **Search execution & throttling:**
  - Debounced `100 ms` on keystrokes; results are batched for `150 ms` before updating the popover to prevent flicker.
  - Case-insensitive, Unicode-normalized substring match against display names. Hidden files are included only when `show-hidden-files` is enabled.
  - Breadth-first traversal starting from the current folder up to `MAX_DEPTH = 5` subdirectories deep, capped at `MAX_RESULTS = 10` per category.
  - **Categories (displayed in strict order; empty categories hidden):**
    1. **In This Folder** (direct children of current directory)
    2. **Below This Folder** (descendants up to depth 5, showing relative subfolder path)
    3. **Bookmarks** (matches against bookmark basename and custom name)
    4. **Recently Used** (optional history index results, deduplicated against local and deep results)
  - Within each category: **prefix ("begins with") matches** sort alphabetically ahead of **substring ("contains") matches**. If a category hits `max_results`, a bold **`More Results …`** row is appended; activating it increases `max_results` by `+10` and `max_depth` by `+1` and re-runs the search.
- **Live directory view syncing:**
  - When the first match is found in the current folder (or if no matches exist, clearing selection), the directory view immediately selects that file.
  - Moving the selection cursor in the search popover schedules a `300 ms` debounced focus/selection update in the directory view if the highlighted match resides in the current folder.
- **Popover interaction & keyboard controls:**
  - Popover appears beneath the LocationBar whenever there is at least one match (width `>= 200 px`, matching LocationBar width; height capped to window height).
  - `Down` / `Tab`: next match (skips category headers, wraps to first).
  - `Up` / `Shift+Tab`: previous match (skips category headers, wraps to last).
  - `Enter` or **Left-click** on a match: closes search and **navigates** to the match (if folder, opens it; if file, navigates to its parent and selects it; resolves links/targets).
  - `Alt+Enter` or **Middle/Right-click** on a match: closes search and **opens the file directly in its default application**.
  - `Escape`: cancels search, hides popover, and returns focus to the directory view.

### 2.4 Error, Empty & Special Folder States

When a directory cannot be loaded (`can_show_folder == false`), the View Switcher and Forward button are disabled and the tab displays a centered status screen:

| Condition | Heading | Subtitle / Action |
| :--- | :--- | :--- |
| `recent://` with system Privacy Mode on | *Privacy mode is on* | *No recent files are remembered* + action button **Change security settings** (opens `settings://security`). |
| Folder does not exist (non-Trash) | *This Folder Does Not Exist* | *The folder "\<name\>" can't be found.* + action button **Create** (creates folder with parents via `mkdir -p` and reloads; shows error dialog if creation fails). |
| Folder does not exist (Trash) | *This Folder Does Not Exist* | *You cannot create a folder here.* |
| Network unavailable | *The network is unavailable* | *A working network is needed to reach this folder* + error details. |
| Permission denied | *This Folder Does Not Belong to You* | *You don't have permission to view this folder.* |
| Unmounted / disconnected remote | *Unable to Mount Folder* | *Could not connect to the server for this folder.* + error details. |
| Load timed out | *Unable to Display Folder Contents* | *The operation timed out.* + error details. |
| Other load failure | *Unable to Show Folder* | *The server for this folder could not be located.* + error details. |

When a directory loads successfully but has **zero visible items** (overlay messages, debounced `200 ms`):
- **Truly empty directory:** Shows `"This Folder does not contain any files"` (or `"Trash does not contain any files"` at `trash:///`, `"There Are No Recent Files"` at `recent://`, `"Access Denied"` if denied in a Miller column).
- **Only hidden files present (while global hidden files are off):** Shows `"This folder only contains hidden files"` with a centered **Show** button. Clicking it sets a temporary per-folder `show_hidden_override` (changes button to **Hide**); navigating away, reloading, or toggling global `Ctrl+H` resets the override.

---

## 3. Directory Views

### 3.1 Common View Architecture & Visual Semantics

#### Zoom Levels
Nine discrete icon sizes (`SMALLEST=16`, `SMALLER=24`, `SMALL=32`, `NORMAL=48`, `LARGE=64`, `LARGER=96`, `HUGE=128`, `HUGER=192`, `LARGEST=256` px), stored independently per view mode:

| View Mode | Default | Minimum | Maximum |
| :--- | :--- | :--- | :--- |
| **Icon Grid** | `LARGE` (64 px) | `NORMAL` (48 px) | `LARGEST` (256 px) |
| **List View** | `SMALL` (32 px) | `SMALLEST` (16 px) | `LARGE` (64 px) |
| **Miller Columns** | `SMALL` (32 px) | `SMALLEST` (16 px) | `NORMAL` (48 px) |

- Controlled by `Ctrl++` / `Ctrl+=` (Zoom In), `Ctrl+-` (Zoom Out), `Ctrl+0` (Reset to view's default), `Ctrl+Scroll Wheel` (accumulates smooth scroll delta; triggers step at `±0.5`), or the AppMenu `-` / `100%` / `+` controls (percentage shown relative to the active view's default icon size).

#### Click Zones & Hover Selection Helper
Every item hit-test classifies pointer coordinates into one of:
- `HELPER`: The circular selection badge overlaid on the top-start corner of an item's icon on hover/selection (`selection-add` `+` when hovered unselected, `selection-checked` `✓` when selected, `selection-remove` `×` when selected & hovered; hidden on active drop targets).
  - Unmodified left-click on `HELPER` **toggles that single item's selection** without clearing other selected items (deselect occurs on mouse release so dragging a selected item still works).
- `ICON` / `NAME`: The item's icon or filename label text.
  - Hovering a folder's `ICON` or `NAME` shows a pointing-hand cursor (`pointer`) when single-click folder navigation is active (`singleclick-select == false`) and `<= 1` item is selected.
- `EXPANDER`: Tree disclosure triangle (and adjacent padding) in List View; left-clicking expands/collapses the row.
- `BLANK_PATH` / `BLANK_NO_PATH`: Whitespace around an item or in non-name columns; unmodified left-click clears selection and allows rubber-band dragging.

#### Single-Click vs Double-Click Activation (`singleclick-select` preference)
- **Default (`singleclick-select == false`, elementary OS default — "Single-click folders, double-click files"):**
  - Unmodified single left-click on a **folder** (`ICON` or `NAME`) when `<= 1` item is selected opens/navigates into it on button release (unless dragged past threshold).
  - Unmodified single left-click on a **regular file** selects it; **double-click** opens/executes it.
  - Unmodified single left-click on an item's `HELPER` badge selects/deselects it without opening it.
  - Clicking an unselected item while multiple items are selected selects only that item (does not immediately open).
- **Double-click to Navigate (`singleclick-select == true`, toggled in AppMenu):**
  - Single left-click selects both folders and files; double-click opens/navigates either.
- **Middle-click** on any item selects it (if unselected) and opens it in a **New Tab** on release.
- **Modifiers:**
  - `Ctrl+Click` on an item toggles its selection (deselecting on release if already selected and not dragged).
  - `Shift+Click` performs contiguous range selection from the anchor to the clicked item.
  - Rubber-banding with `Ctrl` or `Shift` held preserves existing selection to allow multi-group selection.

#### Item Visual States, Thumbnails, Emblems & Color Tags
- **Cut files:** Rendered at `50%` opacity while on the clipboard as `cut`.
- **Hidden files** (basename starts with `.`, starts with `~`, or ends with `~`): Rendered at `75%` opacity and darkened.
- **Image thumbnails:** Displayed with a subtle card/checkerboard frame. Generated asynchronously for the visible viewport range plus `50` items above and below, throttled by `50–500 ms` depending on item count, respecting `show-local-thumbnails` and `show-remote-thumbnails`. While loading, an `image-loading` placeholder is shown.
- **Emblems:**
  - Symlinks (and `.desktop` link files): `emblem-symbolic-link`.
  - Non-writable readable items (not in Recent): `emblem-readonly`; unreadable items: `emblem-unreadable`.
  - Git plugin (local non-FUSE repositories): `emblem-git-modified` (index or worktree modified), `emblem-git-new` (untracked/new).
  - In Icon Grid View, emblems stack vertically at the bottom-end corner of the icon; in List/Column views, emblems render in a dedicated renderer trailing the filename.
- **Color tags:** 10 selectable tag colors (`blue`, `mint`, `green`, `yellow`, `orange`, `red`, `pink`, `purple`, `brown`, `slate`) plus `none`, persisted in `metadata::color-tag` and painted as a rounded pill background behind the filename text.

#### Floating Overlay Status Bar
Appears in the bottom-end corner of the view `200 ms` after a selection change (hidden when selection is empty, or in Miller Columns when a single non-folder is selected and File Preview is enabled):
- **Single regular file:** `<name> - <MIME description> (<size>)`. If an image (excluding SVG, TIFF, JP2), asynchronously reads headers and updates to `<MIME description> (<size> — <W> × <H>)`.
- **Single folder:** Immediately shows `<name> - <MIME description>` with a spinner; after a `1000 ms` delay starts an async `DeepCount` and updates to `<name> - <MIME description> (<N> sub-folders, <M> files) - <size> used` (or notes inaccessible file counts and `"more than <size> used"` if permission errors occurred).
- **Single network item:** Displays its target URI.
- **Multiple selection:**
  - Files only: `<N> files selected (<total size>)`.
  - Folders only: `<N> folders selected`.
  - Mixed: `<N> folders and <M> files selected`.

#### Sorting Rules & Persistence
- **Sort keys:** `Name` (`FILENAME`), `Size`, `Type`, `Modified` (Date).
- **Order:** Ascending or Descending (`Reversed Order`), plus global toggle **Sort Folders before Files** (`sort-directories-first`, default `true`).
  - When `sort-directories-first` is enabled, folders remain ahead of files even when sort order is reversed.
- **Comparator rules:**
  - **Name:** Filenames starting with `.` or `#` sort **after** all other names; remaining names use locale/natural filename collation (`collate_key_for_filename`).
  - **Size:** Folders sort before files and are compared against each other by **visible child item count** (ascending); files are compared by byte size (largest-first in ascending order, reversed in descending). Ties break by Name.
  - **Type:** Folders first, then locale collation of the human-readable MIME description (`GLib.ContentType.get_description`, with `"link to <desc>"` for symlinks). Ties break by Name.
  - **Modified:** Newest-first by default (`modified` descending); ties break by Name.
- **Persistence:** Changing sort column or direction saves `metadata::marlin-sort-column-id` and `metadata::marlin-sort-reversed` on the directory (skipped in admin mode). `recent://` always defaults to `Modified` descending.

---

### 3.2 Icon Grid View (`Ctrl+1`)
- **Layout:** Automatically computes column count to fill viewport width (`columns = -1`), vertical scrolling only.
  - Spacing: `column_spacing = row_spacing = icon_size * (0.4 - zoom_level * 0.03)`.
  - Item width: `icon_size * (2.5 - zoom_level * 0.2)`.
  - Centered icon above centered multi-line word/char-wrapped filename label; emblems rendered directly on the icon.
- **Linear Range Selection:** Overrides default 2D-rectangle `Shift+Click` / `Shift+Arrow` behavior with **linear (reading-order) selection** matching List View:
  - Extending before the first selected item selects `[clicked .. last_selected]`; extending after the last selects `[first_selected .. clicked]`; clicking inside an existing selection trims toward the remembered anchor/direction.
- **Keyboard navigation:**
  - `Left` / `Right` (mirrored in RTL): previous / next item linearly.
  - `Up` / `Down`: moves by `-cols` / `+cols` (clamped to valid item range).
  - Unmodified arrows clear selection and select the target item; `Shift+Arrow` linearly extends selection; `Ctrl+Arrow` moves focus cursor without changing selection; `Shift+Home` / `Shift+End` linearly selects to start / end of directory.
  - `Ctrl+Alt+=` / `Ctrl+Alt++` selects the cursor item; `Ctrl+Alt+-` deselects the cursor item.
- **Rubber-band selection:** Dragging with the primary mouse button starting on blank space or unselected whitespace draws a selection marquee.

### 3.3 List View (`Ctrl+2`)
- **Columns (headers visible, click header to sort/toggle order):**
  1. **Filename** (expandable, resizable, minimum width `preferred-column-width = 180 px`): tree expander arrow + icon + filename (end-ellipsized, left-aligned) + emblems.
  2. **Size** (non-resizable, right-aligned):
     - Regular files: human-readable size (`GLib.format_size`, e.g., `4.2 kB`, `12.8 MB`).
     - Local/mounted folders: `"Empty"` if 0 visible children, `"1 item"` / `"N items"` (respects current `show-hidden-files` setting), or `"—"` / `"Inaccessible"` if unreadable.
  3. **Type** (non-resizable, left-aligned): human-readable MIME type description (e.g., `"Folder"`, `"PNG image"`, `"Plain text document"`), prefixed with `"link to "` for symlinks.
  4. **Modified** (non-resizable, right-aligned, em-space padded so overlay scrollbars do not obscure text): formatted per the AppMenu **Date & Time Format** setting:
     - **ISO:** `YYYY-MM-DD HH:MM:SS`
     - **Locale:** system `%c` format
     - **Informal** (default): `"Today at <time>"`, `"Yesterday at <time>"`, `"<Weekday> at <time>"` (within last 6 days, respecting 12h/24h system clock), or locale date for older items
     - **Compact:** short locale date + `HH:MM`
     - Shows `"Inaccessible"` if timestamp attribute is absent.
- **Expandable Subdirectories (Tree Mode):**
  - Every folder row has an expander disclosure triangle (even empty folders, via a placeholder child).
  - Expanding a row (clicking the expander/xpad or pressing `Right` in LTR / `Left` in RTL) changes the folder icon to its `-open` variant, lazily loads that subdirectory into the tree model, and monitors it for changes.
  - Collapsing a row (clicking the expander or pressing `Left` in LTR / `Right` in RTL; if the cursor is on a non-expanded child row, `Left` collapses its parent) reverts the folder icon and schedules unloading its children after a **2-second** grace period (cancelled if re-expanded before expiry).
- **Click & Rubber-banding:**
  - Clicking outside the active text/icon area in the Filename column or anywhere in Size/Type/Modified columns counts as blank space (unselects all on unmodified click and allows starting rubber-band selection).

### 3.4 Miller Columns View (`Ctrl+3`)
- **Layout:** A horizontal chain of nested resizable split panes (`Slot 0`, `Slot 1`, …, `Slot N-1`) inside a horizontally scrollable viewport (no vertical outer scroll; each column scrolls vertically independently).
  - Each column is a single-column `ColumnView` (no column headers, no expanders, `show_expanders = false`) with icon + filename + emblems.
  - **Column width calculation:** Upon loading, each column sizes to `preferred-column-width` (`180 px`) + `icon_size + 64 px` (or wider to fit empty/access-denied messages). Users can manually drag pane dividers to resize any column; a `120 px` trailing `END_GAP` ensures room to widen the rightmost column.
- **Opening & Collapsing Columns:**
  - **Single-click on a folder** (wait `300 ms` to distinguish from double-click; view temporarily freezes during the window): if not double-clicked and not dragged, **appends a new child column** to the right of the clicked column, truncating any previously open sibling columns beyond the clicked column, selects the opened folder in its parent column, and activates the new child column.
  - **Double-click on a folder:** cancels the single-click timer and **promotes the folder to be the new root (`Slot 0`)**, collapsing all ancestor columns.
  - **Single-click on a non-folder file:** selects it in its column, truncates any columns to the right of that column, and (if `show-file-preview` is enabled) opens the **Details/Preview Column**.
  - **Double-click on a non-folder file:** cancels the timer, clears the preview column, and opens/executes the file.
  - **Clicking an earlier column** activates that column and immediately **truncates all columns to its right**, updating the LocationBar and Sidebar to that column's URI.
  - **External navigation:**
    - Sidebar clicks replace the root (`make_root = true`).
    - PathBar / Back / Forward requests check whether the target URI is a descendant of any existing column (scanning right-to-left): if so, truncates to that ancestor and opens intermediate columns down to the target; otherwise resets `Slot 0` to the new location.
  - **Hidden files toggled off:** Scans columns left-to-right; if any column beyond `Slot 0` is a hidden directory, truncates the chain to its parent column.
  - **Open folder deleted:** If a folder currently displayed in `Slot k+1` is deleted from `Slot k`, truncates after `Slot k`.
- **Animated Horizontal Scrolling:**
  - Whenever a column becomes active, resizes, loads, or the preview column appears/disappears, waits `200 ms` until realized & loaded, then smoothly scrolls horizontally (60 fps sinusoidal ease-out) so the active column's left and right edges are in view. Immediately aborts animation if the user manually scrolls. Startup/tab-switch scrolls without animation.
- **Miller Keyboard Navigation (unmodified, when not renaming):**
  - `Right` (LTR) / `Left` (RTL): if a folder is selected and already open in the next column, focuses the next column and selects its first item; if a folder is selected and not yet open, appends and opens its column.
  - `Left` (LTR) / `Right` (RTL): clears any file preview and moves focus to the previous column (selecting its first item if empty).
  - `Backspace`: if `current_column > 0`, truncates to the parent column and clears preview; if at root (`Slot 0`), performs `Go Up`.
- **Right-Most File Preview / Details Column:**
  - Controlled by AppMenu toggle **File Preview (Column View)** (`show-file-preview`, default `true`).
  - Appears `200 ms` after selecting a **single non-folder file** in the active column (destroyed immediately when selection changes, becomes multi-select, selects a folder, or navigates).
  - **Preview area (`512 × 512 px` max, only for readable files `<= 2 MiB`):**
    - **Images:** Renders the image directly with card + checkerboard styling.
    - **PDFs:** Renders page 1 onto a white surface.
    - **Text files (`text/*` or `application/sql`):** Read-only scrollable text preview.
    - **Other files / oversized / unreadable:** Displays the file's icon (`48 px`).
  - **Metadata grid:**
    - *Name*, *Size* (real/sparse-aware size), *Created* (if available), *Modified* (formatted using user's Date Format setting), *Deleted* (if trashed), *Media type* (raw MIME string), *Resolution* (async `W × H px` for images), *Target* (if symlink), *Original Location* (clickable link if trashed).
  - **Footer action:** **Properties…** button opening the full Properties dialog for the file.

---

## 4. Sidebar

The sidebar is a vertical scrollable list of three collapsible categories (each expander's open/closed state is persisted in settings) plus a bottom action bar:

1. **Bookmarks** (`sidebar-cat-personal-expander`)
2. **Storage** (`sidebar-cat-devices-expander`)
3. **Network** (`sidebar-cat-network-expander`, hidden in admin mode)
4. **Action Bar (bottom, hidden in admin mode):** Full-width **Connect Server…** button (`Alt+C`).

- **Synchronization:** Whenever the active tab's URI changes (debounced `100 ms`), the matching row across all three lists is highlighted and all others unselected.
- **Click behavior on any sidebar row:**
  - **Left-click (activate):** Opens location in the current tab (for unmounted volumes, mounts first with spinner, then opens).
  - **Middle-click** or **`Ctrl+Left-click`:** Opens location in a **New Tab**.
  - **Right-click** or `Menu` key: Opens that row's context menu.

### 4.1 Bookmarks Section (Personal Folders & Trash)
1. **Home** (pinned, permanent; tooltip `Alt+Home` — *View the home folder*; cannot drop items above or directly below Home).
2. **Recent** (pinned, permanent; shown if `recent://` is supported; tooltip `Alt+R` — *View the list of recently used files*; items may be inserted after it).
3. **User Bookmarks** (persisted in `~/.config/gtk-3.0/bookmarks`, migrating from legacy `~/.gtk-bookmarks` if absent; monitored for external edits):
   - **Initial defaults** (when no bookmark file exists): populated from XDG personal directories in order — **Documents**, **Downloads**, **Music**, **Public**, **Pictures**, **Templates**, **Videos**.
   - **Deduplication & exclusions:** Duplicate URIs are disallowed; Home and `/` cannot be added as custom bookmarks (already built-in).
   - **Renaming:** Press `F2` or choose *Rename* from context menu to switch the row label to an inline text entry. `Enter` saves (if set equal to basename, clears custom name); `Escape` or focus-out cancels.
   - **Reordering:** Non-pinned bookmarks can be dragged vertically to reorder within the Bookmarks list (shows a semi-transparent drag ghost of the row and a slide-up horizontal drop separator between rows).
4. **Trash** (pinned, permanent; hidden in admin mode; tooltip `Alt+T` — *Open the Trash*; items may be inserted before it, not after). Icon dynamically switches between empty (`user-trash`) and full (`user-trash-full`) via `TrashMonitor`.

### 4.2 Storage (Devices) Section
Sorted by drive/volume/mount sort keys (`File System` always first):
1. **File System** (pinned, permanent; URI `file:///`; tooltip `Alt+/` — *View the root of the local filesystem*).
2. **Mounted & Unmounted Volumes** (`VolumeRow`): displays `<Volume Name> (<Drive Name>)` when associated with a drive.
   - Clicking an unmounted volume mounts it asynchronously (displaying a spinner in place of the eject button) and opens it once mounted.
3. **Bind / Volumeless Mounts** (`VolumelessMountRow`): native non-shadowed mounts without a `Volume`, labeled `<Mount Name> (Bind mount)`.
4. **Empty / Unformatted Drives** (`DriveRow`): tracked internally (currently hidden in the UI; if activated, warns that the drive contains no accessible data).
- **Inline Free-Space Indicator:**
  - Every mounted storage row (including `File System` and supported mounts; skipped for `sftp`/`davs` or offline `smb`/`afp`) queries filesystem capacity and displays a slim flat `LevelBar` beneath the label representing `(capacity - free) / capacity` with warning offsets at **90%** (low), **95%** (high), and **100%** (full).
  - Hover tooltip displays `<path>\n<X> free\n<Y> used of <Z>` (or `<name> (Not mounted)` when unmounted).
  - Automatically refreshes `250 ms` after files are added or deleted in any directory view.
- **Inline Unmount / Eject Button:**
  - Revealed at the end of a mounted row whenever `can_unmount` is true (`media-eject-symbolic`; tooltip `"Eject '<name>'"` if single-volume ejectable drive, else `"Unmount '<name>'"`). Clicking runs unmount or eject with a cross-faded spinner.

### 4.3 Network Section
Hidden when running as administrator:
1. **Entire Network** (pinned, permanent; URI `network://`; tooltip `Alt+N` — *Browse the contents of the network*).
2. **Mounted Remote Shares** (`NetworkRow`): automatically added for non-shadowed mounts using `smb`, `ftp`, `sftp`, `afp`, `dav`, or `davs`, labeled `<Name> (<scheme>)`, sorted by `hostname + scheme + name`, with inline unmount button and free-space bar where supported.
3. **Cloud Provider Accounts** (via CloudProviders plugin): dynamically lists synced cloud accounts with status spinner (when syncing), error badge (on error), and provider-supplied context menu actions.

### 4.4 Sidebar Drag-and-Drop Targets
- **Reordering a bookmark row:** Dragging a non-pinned bookmark row over the lower half of another eligible row reveals a horizontal separator; dropping moves the bookmark immediately after that row and persists the list.
- **Adding a new bookmark by drag:** Dragging a **single** file/folder URI onto the bottom edge (`y > row_height - 1`) of a row in the Bookmarks list (where insertion is allowed and the URI is not already bookmarked) reveals the horizontal separator with `LINK` cursor; dropping inserts the bookmark at that position. (Disabled for Storage and Network lists.)
- **File operations onto a sidebar row:** Dragging one or more file/folder URIs onto the body of a bookmark, Trash, or mounted storage/network row highlights the row and determines valid actions via standard drop rules (Move / Copy / Link / Ask; dropping onto Trash restricts to **Move**). Dropping performs the file operation with that row's target folder as destination.

### 4.5 Sidebar Context Menus

| Sidebar Row Type | Context Menu Items |
| :--- | :--- |
| **Pinned/Permanent Bookmark** (`Home`, `Recent`) | *Open*, —, *Open in New Tab*, *Open in New Window* |
| **User Bookmark** | *Open*, —, *Open in New Tab*, *Open in New Window*, —, *Remove*, *Rename* (`F2`) |
| **Trash** | *Open*, —, *Open in New Tab*, *Open in New Window*, —, *Permanently Delete Trash* (or *Permanently Delete All Trash* when mounted volumes also have trash; disabled when Trash is empty) |
| **Volume (mounted)** | *Open*, —, *Open in New Tab*, *Open in New Window*, —, *[Permanently Delete Trash on this Mount]* (if mount has trash), *Unmount* (if unmountable), —, *Properties* (Volume Properties), —, *[Safely Remove]* (if hotplug drive) |
| **Volume (unmounted)** | *Open*, —, *Open in New Tab*, *Open in New Window*, —, *Properties* (mounts first, then shows Volume Properties), *Mount*, —, *[Safely Remove]* (if hotplug) or *[Eject Media]* (if ejectable) |
| **File System / Bind Mount / Network Mount** | *Open*, —, *Open in New Tab*, *Open in New Window*, —, *[Permanently Delete Trash on this Mount]*, *[Unmount]*, —, *Properties* |
| **Cloud Provider Row** | Standard Open items + provider's custom menu section |
| **Empty Hotplug Drive** | *Safely Remove* |

---

## 5. File Operations & Dialogs

### 5.1 Open, Execute & Open With
- **Single folder (or mountable / network root):** Navigates in current tab (`Enter` / click), **New Tab** (`Shift+Enter`, `Space`, middle-click), or **New Window** (`Ctrl+Shift+Enter`).
- **Single executable file:**
  - If its MIME type inherits from `text/plain` (e.g., shell scripts), default activation **opens it in the default text editor** rather than running it; executing it requires right-click → **Run**.
  - Non-text executables (binaries, `.desktop` launchers) execute directly on activation (shows warning dialog on failure).
- **Single non-executable file:** Opens in its default MIME/URI-scheme handler. If no default handler exists, opens the **Choose Application** dialog (`ChooseAppDialog`), which shows recommended applications and a **"Set as default"** checkbox (checked by default; omitted when choosing an app for a directory).
- **Multiple selection activation:**
  - If `<= 10` items and either no single shared default app exists or the default app is Files itself: each selected folder opens in a **New Tab** (or New Window if requested), and each selected file opens individually.
  - If a common non-Files default app exists across all selected items, all selected files are passed together to that app.
- **Open With submenu:** Computes the intersection of installed apps supporting all selected files' MIME types (excluding Files itself and the default app unless executable, deduplicated by display name + executable). For remote non-local files, filters to apps supporting URIs. Includes *Other Application…* for single selections.
- **Restrictions:**
  - Opening files inside **Trash** is blocked with an error dialog: *"“\<name\>” must be moved from Trash before opening"*.
  - Streaming audio/video files over `ftp://` or `sftp://` is blocked with a warning dialog.

### 5.2 Create New Folder, Empty File & Templates
- **New Folder (`Ctrl+Shift+N` or Background Menu → *New* → *Folder*):**
  - Creates `"untitled folder"` in the current writable directory. If it already exists, increments sequentially (`"untitled folder 2"`, `"untitled folder 3"`, …), truncating safely in UTF-8 to filesystem `NAME_MAX`/`PATH_MAX` and sanitizing FAT-illegal characters (`/:;*?\<> `) to `_` if rejected as invalid filename.
  - Once added to the model and sorted, automatically enters **inline rename** on the newly created folder.
- **New Empty File (Background Menu → *New* → *Empty File*):**
  - Creates `"new file"` (subsequent collisions use duplicate naming: `"new file (copy)"`, `"new file (copy 2)"`, …) and immediately enters **inline rename**.
- **New from Template (Background Menu → *New* → *Template* → …):**
  - Recursively scans the user's XDG `Templates` directory (ignoring backup files and empty folders, sorted case-insensitively with subfolders before files, capped at **2048** total items with `"…too many templates"` overflow indicator).
  - Creates `"Untitled <template_basename>"` copied from the template (deduplicated on collision) and immediately enters **inline rename**.

### 5.3 Rename (Inline Single-Item & Multi-Item Bulk Rename)

#### Single-Item Inline Rename (`F2` or Context Menu → *Rename…*)
- Enabled when the current directory is writable (or remote), not in Trash/Recent/network-root, and not already renaming.
- **View locking:** Freezes view updates, hides vertical scrollbar, disables scrolling, scrolls the target item into view (waiting up to `1 s` for scrolling to settle), and opens an inline editor over the filename.
- **Smart initial text selection:**
  - For **folders:** selects the entire name.
  - For **files:** selects only the basename, excluding the extension — including compound archive extensions (e.g., `.tar.gz`, `.tar.bz2`, `.tar.xz`, etc.).
- **Keyboard & pointer rules during editing:**
  - `Enter` / `KP_Enter` (unmodified only — `Ctrl+Enter` is left untouched for CJK IME commit): commits rename.
  - `Escape`: cancels rename and restores original name.
  - `Ctrl+Z`: resets editor text back to the original name.
  - Clicking outside the inline editor: **commits** the edit (does not discard).
- **Validation & edge cases:**
  - Strips leading and trailing whitespace. Blank strings or unchanged names cancel silently without error.
  - On collision or filesystem error, shows `"Could not rename to '<name>'"` error dialog with the OS error message.
  - On success, re-sorts the view, selects and scrolls to the renamed item, and records an Undo action.

#### Multi-Item Bulk Rename (`F2` or *Rename…* with `>= 2` items selected)
Opens the **Bulk Rename** modal dialog for all selected files sharing the first item's parent directory:
- **Basename mode (3-way toggle):**
  - **Keep:** retains each file's original basename (extensions up to 3 chars after last `.` are preserved separately).
  - **Replace:** replaces the entire basename with user-entered text.
  - **Modify:** find-and-replace substring (`Text to be replaced` → `Replacement text`) within each original basename.
- **Prefix & Suffix Modifiers** (up to 1 Prefix and 1 Suffix via *Add Prefix…* / *Add Suffix…* menus; each configurable via popover with *Separator* [up to 3 chars], *Apply*, *Cancel*, *Delete*):
  - **Number Sequence:** *Start Number* (default `1`), *Digits* (zero-padding width, default `1`), *Reverse Order* checkbox. When a number sequence is present, reveals **"Number in order of:"** radio selector (`Name`, `Date created`, `Date modified`, `Size`).
  - **Creation Date (Date):** source (`Date created`, `Date Modified`, `Current Date`) and format (`Default Date`, `Default Date & Time`, `Locale`, `ISO Date`, `ISO Date & Time`).
  - **Fixed Text:** literal string up to 64 characters.
- **Live preview & validation (250 ms debounce):**
  - Lists every item's old name → new name with status (`VALID`, `IGNORED` if unchanged, `INVALID` if duplicate among generated names or already exists on disk).
  - The **Rename** button is enabled only when **zero** rows are `INVALID`. Applying renames all changed items and records undo actions.

### 5.4 Copy, Copy as Link, Cut, Paste & Duplicate
- **Clipboard formats exported:** `x-special/gnome-copied-files` (prefixed with `copy`, `cut`, or `link` + `\r\n`-separated escaped URIs), `image/png` (pixbuf when pasting a single image into image editors), and `UTF8_STRING` (sanitized paths for pasting into text editors/terminals).
- **Copy (`Ctrl+C`):** Copies selected items. If triggered inside **Trash**, shows a warning (*"Cannot copy files that are in the trash — Cutting the selection instead"*) and performs **Cut** instead.
- **Copy as Link (`Ctrl+Shift+C`):** Marks selected items for symbolic link creation on paste (disabled in Trash and Recent).
- **Cut (`Ctrl+X`):** Marks selected items for move (requires writable directory); cut items render at 50% opacity until pasted or clipboard ownership changes.
- **Paste (`Ctrl+V`):** Pastes clipboard items into the **current folder** (disabled in Recent or read-only folders, and refuses pasting links into Trash).
  - **Same-folder Copy → Duplicate:** Pasting `copy` items into the same parent directory automatically runs a **Duplicate** operation (no conflict prompt), generating unique names:
    - `<base> (copy)<ext>`, `<base> (copy 2)<ext>`, `<base> (copy 3)<ext>`, … (extensions of length `1..4` chars preserved after `(copy)`).
    - Links follow `<name> (link)`, `<name> (link 2)`, … (no extension splitting).
  - **Move to Trash:** Pasting `cut` items into `trash://` executes a Trash/Move operation. Copying into Trash is rejected with an error dialog.
  - **Clipboard clearing:** After a `cut` or `link` paste completes, the clipboard is cleared; after a `copy` paste, clipboard contents remain reusable.
- **Paste into Folder (`Ctrl+Shift+V`):** When a single writable folder is selected (and is not itself on the clipboard), pastes into that selected folder; if 0 items or a non-folder is selected, falls back to the current folder; if multiple items are selected, beeps and ignores.

#### File Conflict Resolution Dialog
Shown during Copy or Move when a destination name already exists (different parent folder):
- Displays side-by-side metadata (64 px thumbnail/icon, size, modified time, and MIME type if types differ) for **Original file** and **Replace with**.
- **Folder-onto-folder:** Prompts *"Merge folder "\<name\>"?"* and relabels the primary destructive button to **Merge** (recursively merges contents, prompting per conflicting inner file).
- **File-onto-folder / File-onto-file:** Prompts *"Replace folder/file "\<name\>"?"* with destructive **Replace** button.
- **Actions:**
  - **Skip:** leaves existing destination untouched.
  - **Select a new name for the destination** (expander with editable entry + *Reset* button; selects basename without extension): entering a distinct non-empty name swaps *Replace* for **Rename** and disables *Apply to all*.
  - **Keep Newest:** skips if the existing destination was modified more recently than the source.
  - **Cancel:** aborts the entire transfer job.
  - **Apply this action to all files** checkbox (mutually exclusive with manual Rename).

### 5.5 Trash, Restore, Empty Trash & Permanent Delete
- **Move to Trash (`Delete` / `KP_Delete` or Context Menu → *Move to Trash*):**
  - Requires writable directory (otherwise shows `"Cannot remove files from here"` warning).
  - Moves items to Trash when the filesystem has trash support, not in Trash, and not in admin mode.
  - Automatically falls back to **Permanent Delete** (with confirmation) when already inside Trash, running as administrator, or on filesystems lacking trash support.
  - In `recent://`, moves the underlying target file(s) to Trash and reloads the Recent view.
  - After deletion, restores the focus cursor to the deleted item's former index position.
- **Permanent Delete (`Shift+Delete` or destructive Context Menu → *Delete Permanently*):**
  - Displays a confirmation dialog (*"Permanently delete “\<name\>”?"* or plural count, warning items are not recoverable, with Cancel / destructive Delete).
  - Inside Trash, prompts *"Are you sure you want to permanently delete … from the trash?"*.
- **Restore from Trash (Context Menu → *Restore from Trash* or Trash Action Bar):**
  - Only offered when all selected items are in the **root** of `trash://` (nested items inside a trashed folder restore with their parent).
  - Groups items by their original parent directory (`trash::orig-path`). If an original parent folder no longer exists, prompts once per missing folder: *"The original folder \<path\> no longer exists"* with **Ignore** / **Recreate** (creates directory with parents and restores into it). Items with unknown original locations show a warning dialog.
- **Trash Bottom Action Bar (Trash Plugin):**
  - Automatically attached to any tab viewing `trash://`, removed when navigating elsewhere.
  - Two buttons (disabled when Trash is empty):
    - With no selection: **Restore All** (selects all and restores) and **Empty the Trash** (destructive).
    - With active selection: **Restore Selected** and **Delete Selected** (destructive permanent delete).
- **Empty Trash:**
  - Triggered from Trash Action Bar or Trash/Mount sidebar context menu.
  - Prompts confirmation (*"Permanently delete all items from Trash?"* for global trash across all mounts, or mount-specific wording for a single mount) with Cancel / destructive Empty Trash.
  - Deletes contents recursively, purges Trash-related entries from the Undo stack, and plays the empty-trash sound.

### 5.6 Undo / Redo (`Ctrl+Z` / `Ctrl+Shift+Z`)
- Application-wide stack holding up to **10** operations (protected against rapid key-repeat re-entry).
- **Undoable/Redoable actions:** Copy, Duplicate, Move, Rename, Create Empty File, Create File from Template, Create Folder, Move to Trash (matches original URI + mtime in Trash to restore), Create Link, Restore from Trash.
- Performing a new action clears the Redo stack. Emptying Trash strips `MOVETOTRASH` and affected entries from the stack.
- The **AppMenu** Undo/Redo buttons dynamically update their tooltips to describe the next action (e.g., `"Undo Rename"`, `"Redo Move"`, or `"No operation to undo"`).

### 5.7 Properties Dialogs (`Alt+Return` / Context Menu → *Properties*)
- **File & Folder Properties (`PropertiesWindow`):**
  - **Header:** 48 px icon with up to 3 overlaid emblems; editable filename entry for a single writable item (commits on `Enter` or focus-out, selects basename excluding extension), read-only selectable label for read-only items, or summary label (`"N selected items (X folders, Y files)"`) for multi-selection.
  - **General Tab:**
    - *Size* (with spinner and async `DeepCount` for folders; sparse-aware allocated size for files; info warning icon if any files were unreadable due to permissions), *Type* (single item), *Contains* (subfolder/file count when only folders selected and non-empty), *Created* & *Modified* (ISO format, single item), *Deleted* (if trashed), *Media type* (MIME type or comma-joined list when sharing a default app), *Resolution* (async `W × H px` for single image), *Location* (clickable link when all items share a parent), *Target* (symlink target), *Original Location* (clickable link if trashed), *Open with* dropdown (for non-folders with a common default app; changing updates the system default MIME handler; includes *Other Application…*), and *Device Usage* capacity bar (shown when selection contains a directory, mountable, or `/`).
  - **Permissions Tab:**
    - *Owner* dropdown (editable only when root; otherwise static label), *Group* dropdown (editable by owner or root), 3 rows (**Owner**, **Group**, **Everyone**) each with **Read**, **Write**, **Execute** toggle buttons, symbolic permission preview (`-rwxr-xr-x` including setuid/setgid/sticky `s`/`S`/`t`/`T`), and a 3-digit octal `chmod` entry synchronized bidirectionally (`60 ms` debounce). Entire panel is insensitive when permissions cannot be modified (e.g., non-owner or trashed).
- **Disk / Volume Properties (`VolumePropertiesWindow`, from Sidebar Storage/Network → *Properties*):**
  - Displays 48 px volume icon (with `emblem-readonly` if mounted RO), volume name, clickable *Location*, filesystem *Format*, and *Device Usage* capacity bar (`<X> free out of <Y>`). For unmounted volumes, mounts first before opening.

### 5.8 Show Hidden Files, Sort By, Refresh & Progress Feedback
- **Show Hidden Files (`Ctrl+H` or AppMenu → *Hidden Files*):** Toggles global `show-hidden-files`, clears selection, updates directory views, recalculates folder child counts, and in Miller View truncates columns at any now-hidden folder.
- **Sort By (Background Context Menu → *Sort by* or List View column headers):** Radio choices *Name*, *Size*, *Type*, *Date*, plus checkboxes *Reversed Order* and *Folders Before Files*.
- **Refresh (`F5`, `Ctrl+R`, or LocationBar Refresh icon):** Suppressed if the active tab is already loading. Preserves current selection, triggers a `100 ms` debounced directory reload propagated to all tabs showing that directory, and refreshes the sidebar.
- **Long-Running Operations Progress UI:**
  - Operations taking longer than `~1 second` (`2 × 500 ms` checks while unpaused) open a floating **File Operations** progress dialog displaying progress bars, remaining file counts, transfer-rate ETA (after `3 s`), and per-operation Cancel buttons.
  - Updates desktop launcher/dock progress bar while active.
  - When an uncancelled operation finishes while Files does not have window focus, posts a desktop notification (`"Completed <title>"` / `"All file operations have ended"`).

### 5.9 Open Terminal Here, Wallpaper & Plugin Context Actions
- **Open in Terminal:** Upstream elementary OS Files does **not** hardcode a terminal launcher in its core binary; instead, **"Open in Terminal"** (along with *Archive*, *Print*, etc.) is provided dynamically through:
  1. The **Contractor plugin** (`plugins/contractor`), which queries system `.contract` files matching the selected items' MIME types (or `inode/directory` when right-clicking background space) — including `open-pantheon-terminal-here.desktop` / Terminal's folder contract — and appends them after a separator in the context menu.
  2. The **Open in** submenu on folders (listing apps registered for `inode/directory`).
- **Set as Wallpaper:** Appears at the bottom of the context menu when a single image file (`image/*`) is selected (outside Trash); invokes the desktop Wallpaper portal.
- **Send by Email (plugin):** Appends *Send by Email* when one or more readable non-directory files are selected (outside Trash); invokes the desktop Email portal with attached file descriptors.
- **Color Tags (plugin):** Appends an inline horizontal row of 11 circular color swatches (`None` + 10 colors) to selection context menus (outside Trash).

---

## 6. Complete Keyboard Shortcuts Reference

### 6.1 Application, Window & Tab Shortcuts
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Ctrl+Q` | Quit Files | Closes all windows cleanly (saves first window geometry & tabs). |
| `Ctrl+N` | New Window | Opens a new window at Home (`500 ms` debounce). |
| `Ctrl+T` | New Tab | Opens Home in a new tab using preferred view mode. |
| `Ctrl+W` | Close Tab | Records URI to Closed Tabs; opens Home if closing the last tab. |
| `Ctrl+Shift+K` | Duplicate Tab | Duplicates current tab's location and view mode. |
| `Ctrl+Alt+N` | Move Tab to New Window | Moves active tab into a new window. |
| `Ctrl+Tab` / `Ctrl+Page_Down` | Next Tab | Switches to next tab. |
| `Ctrl+Shift+Tab` / `Ctrl+Page_Up` | Previous Tab | Switches to previous tab. |
| `Ctrl+Alt+Left` (RTL: `Right`) | Focus Sidebar | Moves keyboard focus to the Sidebar. |
| `Ctrl+Alt+Right` (RTL: `Left`) | Focus Directory View | Moves keyboard focus to the active tab's directory view. |

### 6.2 Navigation & LocationBar Shortcuts
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Alt+Left` / `XF86Back` (RTL: `Alt+Right`) | Back | Goes back 1 step in tab history. |
| `Alt+Right` / `XF86Forward` (RTL: `Alt+Left`) | Forward | Goes forward 1 step in tab history. |
| `Alt+Up` | Go Up | Navigates to parent folder and selects previous folder. |
| `Alt+Down` | Open Selected Folder | Opens a single selected folder in the current view. |
| `Alt+Home` | Go to Home | Navigates to Home directory. |
| `Alt+R` | Go to Recent | Navigates to `recent://`. |
| `Alt+T` | Go to Trash | Navigates to `trash://`. |
| `Alt+/` | Go to File System | Navigates to `file:///`. |
| `Alt+N` | Go to Network | Navigates to `network://`. |
| `Alt+C` | Connect to Server | Opens Connect Server dialog. |
| `Ctrl+L` | Edit Path | Focuses LocationBar in Path Entry Mode (or switches from Search to Path Entry). |
| `Ctrl+F` | Find / Search | Focuses LocationBar in Search Mode. |
| Any printable non-space key (in view) | Quick Search | Enters Search Mode seeded with the typed character. |
| `F5` / `Ctrl+R` | Refresh | Reloads active directory and sidebar. |
| `Tab` (in Path Entry) | Accept Completion | Appends inline ghost directory completion. |
| `Ctrl+Up` (in Path Entry) | Strip Last Segment | Moves typed path up one directory level. |
| `Ctrl+Down` / `Escape` (in Path Entry) | Cancel Path Edit | Restores breadcrumbs and focuses view. |
| `Up`/`Down`/`Tab`/`Shift+Tab` (in Search) | Navigate Matches | Cycles search results (skipping headers, wrapping). |
| `Enter` (in Search) | Navigate to Match | Navigates to selected search result. |
| `Alt+Enter` (in Search) | Open Match | Opens selected search result in its default app. |
| `Escape` (in Search) | Cancel Search | Closes popover and focuses view. |

### 6.3 View, Zoom & Selection Shortcuts
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Ctrl+1` | Icon Grid View | Switches active tab to Icon Grid View. |
| `Ctrl+2` | List View | Switches active tab to List View. |
| `Ctrl+3` | Miller Columns View | Switches active tab to Miller Columns View. |
| `Ctrl++` / `Ctrl+=` / `Ctrl+Scroll Up` | Zoom In | Increases icon size up to view maximum. |
| `Ctrl+-` / `Ctrl+Scroll Down` | Zoom Out | Decreases icon size down to view minimum. |
| `Ctrl+0` | Zoom 1:1 (Default) | Resets zoom to view default. |
| `Ctrl+H` | Toggle Hidden Files | Shows/hides `.`-prefixed and `~`-prefixed/suffixed files. |
| `Ctrl+A` | Toggle Select All | Selects all items, or deselects all if every item is already selected. |
| `Ctrl+Shift+A` | Invert Selection | Inverts the current selection. |
| `Escape` (in view) | Deselect All | Clears current selection. |
| `Ctrl+Alt+=` / `Ctrl+Alt++` | Select Cursor Item | Adds focused item to selection without clearing others. |
| `Ctrl+Alt+-` | Deselect Cursor Item | Removes focused item from selection. |
| `Shift+Home` / `Shift+End` | Select to Start / End | Contiguous selection from anchor to first/last item. |
| `Right` / `Left` (List View, LTR) | Expand / Collapse Row | Expands folder; collapses expanded folder or parent folder (mirrored in RTL). |
| `Right` / `Left` / `Backspace` (Miller, LTR) | Drill Down / Back | Opens/enters child column, focuses parent column, or truncates/goes up (mirrored in RTL). |

### 6.4 File Operation & Menu Shortcuts
| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `Enter` / `KP_Enter` | Open / Activate | Opens folder or launches default app (disabled in Trash). |
| `Shift+Enter` / `Space` | Open in New Tab | Opens selected item(s) in new tab(s) (disabled in Trash). |
| `Ctrl+Shift+Enter` | Open in New Window | Opens selected folder(s) in new window(s). |
| `Ctrl+Shift+N` | New Folder | Creates new untitled folder and begins inline rename. |
| `F2` | Rename / Bulk Rename | Inline rename for 1 item or sidebar bookmark; Bulk Rename dialog for `>= 2` items. |
| `Ctrl+C` | Copy | Copies selection (cuts with warning in Trash). |
| `Ctrl+Shift+C` | Copy as Link | Copies selection for symlink creation on paste. |
| `Ctrl+X` | Cut | Cuts selection (writable directories only). |
| `Ctrl+V` | Paste | Pastes into current folder (duplicates if same folder). |
| `Ctrl+Shift+V` | Paste into Folder | Pastes into single selected writable folder (or current folder if none selected). |
| `Delete` / `KP_Delete` | Move to Trash | Permanently deletes if in Trash, admin mode, or no trash support. |
| `Shift+Delete` | Delete Permanently | Permanently deletes with confirmation dialog. |
| `Ctrl+Z` | Undo | Undoes last file operation (in inline rename: resets text to original name). |
| `Ctrl+Shift+Z` | Redo | Redoes last undone file operation. |
| `Ctrl+D` | Add to Bookmarks | Bookmarks single selected item or current directory (ignored if `> 1` selected or duplicate). |
| `Alt+Enter` | Properties | Opens Properties dialog for selection or current directory. |
| `Menu` / `Ctrl+F10` | Context Menu | Opens context menu for current selection or background (or focused sidebar row). |

---

## 7. Complete Context Menus & AppMenu Breakdown

### 7.1 Directory View — Selected Item(s) Context Menu
Right-clicking an unselected item selects it exclusively; right-clicking an already-selected item preserves multi-selection.

- **Standard Directory (Normal Selection):**
  1. *Run* (single non-folder executable) **OR** *Open in \<Default App\>* (`Enter`, when non-Files default app exists)
  2. *Open in* (folders) / *Open with* (files) submenu:
     - For folders: *New Tab* (`Shift+Enter`), *New Window* (`Ctrl+Shift+Enter`), —, registered folder apps, —, *Other Application…* (single selection)
     - For files: other compatible apps, —, *Other Application…* (single selection)
  3. Separator
  4. *Cut* (`Ctrl+X`), *Copy* (`Ctrl+C`), *Copy as Link* (`Ctrl+Shift+C`)
  5. Conditional paste item (only shown if clipboard can paste): *Paste into Folder* / *Paste Link into Folder* (`Ctrl+Shift+V`, when single writable folder selected) **OR** *Paste* (`Ctrl+V`)
  6. *Select All* (`Ctrl+A`) + *Invert Selection* (`Ctrl+Shift+A`) — or *Deselect All* (`Ctrl+A`) when all selected
  7. Separator
  8. *Move to Trash* (`Delete`, when trash available and non-admin) **OR** *Delete Permanently* (destructive)
  9. *Rename…* (`F2`)
  10. *Add to Bookmarks* (`Ctrl+D`, single local item or remote folder/SMB server, hidden if already bookmarked)
  11. Separator
  12. *Properties* (`Alt+Enter`)
  13. Plugin sections (outside Trash): Contractor actions, *Send by Email* (readable non-folders), Color Tags swatch bar
  14. *Set as Wallpaper* (single `image/*` file)

- **Trash Directory (root-level trashed items):**
  1. *Restore from Trash*, *Delete Permanently* (destructive)
  2. Separator
  3. *Cut* (`Ctrl+X`), *Select All* / *Deselect All* / *Invert Selection*
  4. Separator
  5. *Properties* (`Alt+Enter`)

- **Recent Directory (`recent://`):**
  1. *Open in \<Default App\>* / *Open with* submenu (when applicable)
  2. *Open Parent Folder* (opens parent in a new tab)
  3. Separator
  4. *Remove from History*, *Copy* (`Ctrl+C`), *Select All* / *Deselect All* / *Invert Selection*, *Move to Trash* (`Delete`)
  5. Separator
  6. *Properties* (`Alt+Enter`, single selection only)
  7. Plugin sections (Contractor, Send by Email, Color Tags) + *Set as Wallpaper*

### 7.2 Directory View — Empty Space (Background) Context Menu
Right-clicking blank space clears selection and targets the current directory:

- **Standard Directory:**
  1. *Open in* submenu: *New Tab*, *New Window*, registered folder apps, *Other Application…*
  2. Separator
  3. *Paste* / *Paste Link into Folder* (`Ctrl+V`, shown if clipboard has pastable content)
  4. *Select All* (`Ctrl+A`)
  5. *New* submenu (writable directories only): *Folder* (`Ctrl+Shift+N`), *Empty File*, *Template* submenu (if templates exist)
  6. *Sort by* submenu: radio (*Name*, *Size*, *Type*, *Date*), separator, checks (*Reversed Order*, *Folders Before Files*)
  7. *Add to Bookmarks* (`Ctrl+D`, if not already bookmarked)
  8. Separator
  9. *Properties* (`Alt+Enter`)
  10. Contractor folder actions (e.g., *Open in Terminal*)
- **Trash Directory Background:** Only shows *Paste into Folder* (`Ctrl+V`) + *Select All* if cut files are on the clipboard.
- **Recent Directory Background:** *Select All*, separator, *Sort by* submenu.
- **Network Root (`network://`) Background:** *Open in* submenu, *Add to Bookmarks* (if not bookmarked).

### 7.3 HeaderBar `AppMenu` Popover
1. Linked Zoom controls: Zoom Out (`-`), Reset (`<N>%`), Zoom In (`+`) — insensitive at min/max bounds.
2. Linked Undo / Redo buttons (with dynamic action-specific tooltips).
3. Separator
4. Switches:
   - **Double-click to Navigate** (*"Double-click on a folder opens it, single-click selects it"*)
   - **Sort Folders before Files**
   - **Restore Tabs from Last Time**
5. Separator + **Show in View** header:
   - **Hidden Files** (`Ctrl+H`)
   - **Local Thumbnails**
   - **Remote Thumbnails**
   - **File Preview (Column View)**
6. Separator + **Date & Time Format** header:
   - Radio buttons: **ISO**, **Locale**, **Informal**, **Compact**

---

## 8. Drag-and-Drop Interaction Matrix

### 8.1 Drag Sources & Payload Formats
- **Directory views** export `text/uri-list` (`\r\n`-terminated escaped URIs; resolves target URIs when dragging from `recent://`) and `text/plain` (sanitized paths) with actions `COPY | MOVE | LINK`.
  - Dragging a selected item carries the entire current selection (without deselecting sibling items).
  - Drag icon uses the first dragged file's pixbuf (or generic file icon).
- **Sidebar non-pinned bookmarks** export `text/plain` (internal row ID) with action `MOVE` and a 50% translucent rendered snapshot of the row.

### 8.2 Drop Targets & Action Resolution
Supported incoming drop formats: `text/uri-list`, `XdndDirectSave0` (direct save from apps), `_NETSCAPE_URL` (accepted/no-op), and internal `BOOKMARK_ROW`.

| Drop Target | Allowed Conditions | Default / Suggested Action | Visual & Timing Feedback |
| :--- | :--- | :--- | :--- |
| **Directory View Background** | Current folder is writable | **Move** if same filesystem or source is Trash; **Copy** if cross-filesystem; **Link** only if dropped onto same parent folder (local `file://` only). | Highlights view border. |
| **Subfolder Item (in view)** | Target folder is writable and not in dragged selection | Same FS → **Move**; cross-FS → **Copy**; same parent → **Link**. | Highlights item & switches folder icon to `-drag-accept`. **Spring-loaded:** hovering `1000 ms` automatically navigates into the folder. |
| **Executable File (in view)** | Item is executable | Launches executable passing dropped files as arguments. | Highlights item & shows `system-run` icon. |
| **Expanded Empty Subfolder (List View)** | Dummy child row | Resolves target to the parent folder row. | Highlights folder row. |
| **LocationBar Breadcrumb** | Crumb target folder is writable | Standard Move / Copy / Link / Ask rules. | Highlights hovered breadcrumb as pressed. |
| **Sidebar Row (Body)** | Bookmark / Trash / Mounted Device / Network row | Standard Move / Copy / Link / Ask; **Trash** allows **Move** only (no Copy/Link; no DnD within Trash). | Highlights sidebar row. |
| **Sidebar Bookmark Row (Bottom Edge)** | Single URI not already bookmarked, or dragged `BookmarkRow` | **Link** (adds new bookmark) or **Move** (reorders bookmark). | Slides open horizontal insertion separator. |

### 8.3 Modifier Overrides, Ask Menu & Edge Auto-Scroll
- **Right-drag / Ask action (`Gdk.DragAction.ASK`):** Pops up a modal choice menu at the pointer with valid subset of **Move Here**, **Copy Here**, **Link Here**, separator, **Cancel**.
- **Same-parent protection:** Dropping files onto their own parent directory restricts valid actions to `LINK` only (for local files) so accidental drags do not move files onto themselves.
- **Trash rules:** Dragging *into* Trash strips `COPY` and `LINK` (Move only). Dragging *within* Trash is disallowed. Dragging *out* of Trash defaults to `MOVE` (restores/moves out).
- **Edge auto-scrolling:** While dragging over a directory view, a `50 ms` timer scrolls vertically or horizontally whenever the pointer enters a `40 px` (`2 × 20 px`) band along any edge of the viewport.
