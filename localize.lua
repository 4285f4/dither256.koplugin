local _ = require("gettext")
local ffi = require("ffi")

ffi.cdef[[
int __android_log_print(int prio, const char* tag, const char* fmt, ...);
]]

local function dbg(msg)
    ffi.C.__android_log_print(3, "Dither256", "%s", msg)
end

local T = {}

function T.setup()
    local lang = G_reader_settings and G_reader_settings:readSetting("language") or "C"
    if not lang or lang == "C" or lang == "" or lang:match("^en_US") then
        dbg("localize: language=" .. tostring(lang) .. ", skipped (disabled locale)")
        return
    end

    local dot = lang:find(".%.")
    if dot then
        lang = lang:sub(1, dot - 1)
    end

    local src = debug.getinfo(2, "S")
    local plugin_dir = src and src.source:match("^@(.*)/[^/]+%.lua$")
    if not plugin_dir then
        dbg("localize: cannot resolve plugin dir")
        return
    end

    local mo = plugin_dir .. "/l10n/" .. lang .. "/koreader.mo"
    local f = io.open(mo, "rb")
    if not f then
        dbg("localize: no translation file for " .. lang .. ": " .. mo)
        return
    end
    f:close()

    local ok, err = pcall(_.loadMO, mo)
    if not ok then
        dbg("localize: loadMO failed: " .. tostring(err))
    else
        dbg("localize: loaded " .. mo)
    end
end

return T
