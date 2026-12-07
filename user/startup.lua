-- user/startup.lua — Default Groudon workspace startup script
-- Loaded at shell boot from disk startup.lua (if present) or built-in fallback.

print("[startup.lua] Lua workspace ready")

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
