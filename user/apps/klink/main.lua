-- Settings.app (Klink) controller (Kahlua Lua 5.5)

local current_accent = 0
local accent_names = {
    "Blue", "Purple", "Pink", "Red",
    "Orange", "Yellow", "Green", "Graphite"
}
local scale_values = { 65536, 81920, 98304, 131072 }
local scale_labels = { "100% (1.0x)", "125% (1.25x)", "150% (1.5x)", "200% (2.0x)" }

local function refresh_sys_info()
    local info = ui_sys_info()
    if info ~= nil then
        ui_set_text("sys-version", "Version " .. tostring(info.version) .. " — Rayquaza Desktop")
        ui_set_text("sys-arch", tostring(info.arch))
        local core_word = " CPU cores"
        if info.cores == 1 then
            core_word = " CPU core"
        end
        ui_set_text("sys-cores", tostring(info.cores) .. core_word)
        ui_set_text("sys-ram", tostring(info.ram_mib) .. " MiB RAM")
        ui_set_text("sys-summary", tostring(info.summary))
    end
end

local function open_plug(page_id, title)
    ui_set_active("settings-stack", page_id)
    ui_set_text("hdr-title", title)
    ui_remove_class("btn-back", "hidden")
end

function on_back_home()
    ui_set_active("settings-stack", "page-home")
    ui_set_text("hdr-title", "System Settings")
    ui_add_class("btn-back", "hidden")
end

function on_open_desktop()
    open_plug("page-desktop", "Desktop")
end

function on_open_displays()
    open_plug("page-displays", "Displays")
end

function on_open_network()
    open_plug("page-network", "Network")
end

function on_open_system()
    refresh_sys_info()
    open_plug("page-system", "System")
end

function on_theme_change(idx)
    ui_set_appearance(idx, -1, 0)
    if idx == 1 then
        ui_show_toast("Switched to Dark style")
    else
        ui_show_toast("Switched to Light style")
    end
end

local function select_accent(idx)
    ui_remove_class("accent-" .. tostring(current_accent), "swatch-active")
    current_accent = idx
    ui_add_class("accent-" .. tostring(current_accent), "swatch-active")
    ui_set_appearance(-1, idx, 0)
    ui_show_toast("Accent color: " .. accent_names[idx + 1])
end

function on_accent_blue()     select_accent(0) end
function on_accent_purple()   select_accent(1) end
function on_accent_pink()     select_accent(2) end
function on_accent_red()      select_accent(3) end
function on_accent_orange()   select_accent(4) end
function on_accent_yellow()   select_accent(5) end
function on_accent_green()    select_accent(6) end
function on_accent_graphite() select_accent(7) end

function on_dock_toggle(checked)
    if checked then
        ui_set_text("dock-status", "Automatically hide dock when overlapped by a window")
        ui_show_toast("Pelipper dock intellihide enabled")
    else
        ui_set_text("dock-status", "Dock always stays visible above windows")
        ui_show_toast("Pelipper dock always visible")
    end
end

function on_scale_change(idx)
    local q16 = scale_values[idx + 1] or 65536
    local lbl = scale_labels[idx + 1] or "100% (1.0x)"
    ui_set_text("scale-readout", lbl)
    ui_set_appearance(-1, -1, q16)
    ui_show_toast("Display scale set to " .. lbl)
end

-- Populate hardware specs on startup
refresh_sys_info()
