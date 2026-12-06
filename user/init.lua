-- user/init.lua — Default Groudon Kahlua Lua 5.5 workspace startup script
-- Loaded at shell boot from GFS init.lua (if present) or initrd Slot 8 fallback.

print("[init.lua] Kahlua Lua 5.5 workspace ready")

-- Helper: display active multiplexer panes and monotonic uptime (sys_uptime() returns ms).
global function info()
    local panes = mux_count()
    local up_ms = sys_uptime()
    print("panes=" .. tostring(panes) .. " uptime_ms=" .. tostring(up_ms))
end

global function banner()
    print("Groudon OS — Kahlua Lua 5.5")
    info()
end
