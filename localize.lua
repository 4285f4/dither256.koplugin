local _ = require("gettext")
local ffi = require("ffi")

ffi.cdef[[
int __android_log_print(int prio, const char* tag, const char* fmt, ...);
]]

local android_log_print
do
    local ok, fn = pcall(function() return ffi.C.__android_log_print end)
    if ok then android_log_print = fn end
end

local function dbg(msg)
    if android_log_print then
        android_log_print(3, "Dither256", "%s", msg)
    end
end

local T = {}

--- 加载插件翻译文件。
-- @param dir 插件根目录路径（可选，不传则通过 debug.getinfo 推断）
function T.setup(dir)
    if not G_reader_settings then return end
    -- 优先读 settings（用户手动设置过语言时有值），
    -- 否则读 gettext 当前语言（首次启动时由系统 locale 推断）
    local lang = G_reader_settings:readSetting("language")
                or (_ and _.current_lang ~= "C" and _.current_lang)
    if not lang or lang == "" or lang == "C" or lang == "POSIX" or lang:match("^en[_US]*$") then
        return
    end

    local dot = lang:find(".%.")
    if dot then
        lang = lang:sub(1, dot - 1)
    end

    local plugin_dir = dir
    if not plugin_dir then
        -- 定位 localize.lua 自身所在目录，不依赖调用者栈帧
        local src = debug.getinfo(1, "S")
        plugin_dir = src and src.source:match("^@(.*)/[^/]+%.lua$")
    end
    if not plugin_dir then return end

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
    end
end

return T
