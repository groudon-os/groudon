-- Files.app controller (Kahlua Lua 5.5)

local MAX_ROWS = 20
local current_path = "/"
local current_entries = {}
local history = { "/" }
local history_pos = 1

local function format_size(bytes)
    if bytes >= 1048576 then
        return tostring(math.floor(bytes / 1048576)) .. " MiB"
    elseif bytes >= 1024 then
        return tostring(math.floor(bytes / 1024)) .. " KiB"
    end
    return tostring(bytes) .. " B"
end

local function update_places_highlight(path)
    ui_set_checked("place-home", path == "/home")
    ui_set_checked("place-apps", path == "/apps")
    ui_set_checked("place-settings", path == "/settings")
    ui_set_checked("place-root", path == "/")
end

local function load_directory(path, push_history)
    if path == "" then
        path = "/"
    end
    current_path = path
    if push_history then
        -- Trim forward history when navigating to a new branch
        while #history > history_pos do
            table.remove(history)
        end
        if history[history_pos] ~= path then
            table.insert(history, path)
            history_pos = #history
        end
    end

    ui_set_text("path-display", path)
    update_places_highlight(path)

    local entries = ui_list_dir(path)
    if entries == nil then
        entries = {}
    end
    current_entries = entries

    local shown = #entries
    if shown > MAX_ROWS then
        shown = MAX_ROWS
    end

    if shown == 0 then
        ui_remove_class("empty-state", "hidden")
        ui_set_text("empty-label", "No items in " .. path)
    else
        ui_add_class("empty-state", "hidden")
    end

    for i = 0, MAX_ROWS - 1 do
        local row_id = "row-" .. tostring(i)
        local ent = entries[i + 1]
        if ent ~= nil then
            ui_remove_class(row_id, "hidden")
            ui_set_checked(row_id, false)
            ui_set_text(row_id .. "-name", tostring(ent.name))
            if ent.is_dir then
                ui_remove_class(row_id .. "-dir", "hidden")
                ui_add_class(row_id .. "-file", "hidden")
                ui_set_text(row_id .. "-meta", "Folder")
            else
                ui_add_class(row_id .. "-dir", "hidden")
                ui_remove_class(row_id .. "-file", "hidden")
                ui_set_text(row_id .. "-meta", format_size(ent.size or 0))
            end
        else
            ui_add_class(row_id, "hidden")
        end
    end

    local noun = " items"
    if #entries == 1 then
        noun = " item"
    end
    ui_set_text("status-bar-text", tostring(#entries) .. noun .. " in " .. path)
end

local function join_path(base, name)
    if base == "/" then
        return "/" .. name
    end
    return base .. "/" .. name
end

local function parent_path(path)
    if path == "/" or path == "" then
        return "/"
    end
    local last_slash = 1
    local n = string.len(path)
    for i = 2, n do
        if string.sub(path, i, i) == "/" then
            last_slash = i
        end
    end
    if last_slash <= 1 then
        return "/"
    end
    return string.sub(path, 1, last_slash - 1)
end

local function open_row(idx)
    local ent = current_entries[idx + 1]
    if ent == nil then
        return
    end
    if ent.is_dir then
        load_directory(join_path(current_path, ent.name), true)
    else
        local info = ent.name .. " (" .. format_size(ent.size or 0) .. ")"
        ui_set_text("status-bar-text", "Selected: " .. info)
        ui_show_toast(info)
    end
end

function on_row_0()  open_row(0)  end
function on_row_1()  open_row(1)  end
function on_row_2()  open_row(2)  end
function on_row_3()  open_row(3)  end
function on_row_4()  open_row(4)  end
function on_row_5()  open_row(5)  end
function on_row_6()  open_row(6)  end
function on_row_7()  open_row(7)  end
function on_row_8()  open_row(8)  end
function on_row_9()  open_row(9)  end
function on_row_10() open_row(10) end
function on_row_11() open_row(11) end
function on_row_12() open_row(12) end
function on_row_13() open_row(13) end
function on_row_14() open_row(14) end
function on_row_15() open_row(15) end
function on_row_16() open_row(16) end
function on_row_17() open_row(17) end
function on_row_18() open_row(18) end
function on_row_19() open_row(19) end

function on_place_home()
    load_directory("/home", true)
end

function on_place_apps()
    load_directory("/apps", true)
end

function on_place_settings()
    load_directory("/settings", true)
end

function on_place_root()
    load_directory("/", true)
end

function on_nav_back()
    if history_pos > 1 then
        history_pos = history_pos - 1
        load_directory(history[history_pos], false)
    end
end

function on_nav_forward()
    if history_pos < #history then
        history_pos = history_pos + 1
        load_directory(history[history_pos], false)
    end
end

function on_nav_up()
    local p = parent_path(current_path)
    if p ~= current_path then
        load_directory(p, true)
    end
end

function on_refresh()
    load_directory(current_path, false)
    ui_show_toast("Refreshed " .. current_path)
end

-- Load root directory on startup
load_directory("/", false)
