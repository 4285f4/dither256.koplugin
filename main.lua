--[[
256阶灰度抖动插件 - v12
检测UI弹出状态，避免UI抖动
--]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffi = require("ffi")
local _ = require("gettext")
local localize = require("localize")

ffi.cdef[[
int __android_log_print(int prio, const char* tag, const char* fmt, ...);
]]

local function dbg(msg)
    ffi.C.__android_log_print(3, "Dither256", "%s", msg)
end

-- 图片覆盖率阈值
local IMAGE_COVERAGE_THRESHOLD = 0.075

-- 漫画/图片格式
local ALWAYS_DITHER_FORMATS = {
    cbz = true, cbr = true, cbt = true, cb7 = true,
    jpg = true, jpeg = true, png = true, gif = true,
    bmp = true, tiff = true, tif = true, webp = true,
    svg = true,
}

local Dither256 = WidgetContainer:extend{
    name = "dither256",
    is_doc_only = false,
    hooked = false,
    settings_path = "/sdcard/koreader/dither256_settings.lua",
    global_enabled = false,
    doc_overrides = {},
}

function Dither256:init()
    localize.setup()
    self:loadSettings()

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    if self.global_enabled then
        self:hookUpdateWindow()
    end
end

function Dither256:addToMainMenu(menu_items)
    localize.setup()
    menu_items.dither256 = {
        sorting_hint = "more_tools",
        text = _("256-level grayscale dither"),
        sub_item_table = self:getSubMenuItems(),
    }
end

function Dither256:getSubMenuItems()
    localize.setup()
    local items = {}

    table.insert(items, {
        text = _("Enable dithering globally"),
        checked_func = function() return self.global_enabled end,
        callback = function()
            self.global_enabled = not self.global_enabled
            self:saveSettings()
            if self.global_enabled then
                self:hookUpdateWindow()
            else
                self:unhookUpdateWindow()
            end
        end,
    })

    table.insert(items, {
        text = "─────────────",
        enabled = false,
    })

    local doc_key = self:getCurrentDocKey()
    local current_override = doc_key and self.doc_overrides[doc_key] or nil

    local status_text = _("Follow global")
    if current_override == true then
        status_text = _("Force enable")
    elseif current_override == false then
        status_text = _("Force disable")
    end

    table.insert(items, {
        text = _("Current document: ") .. status_text,
        enabled = false,
    })

    table.insert(items, {
        text = "  → " .. _("Force enable"),
        callback = function()
            self:setDocOverride(true)
        end,
    })

    table.insert(items, {
        text = "  → " .. _("Force disable"),
        callback = function()
            self:setDocOverride(false)
        end,
    })

    table.insert(items, {
        text = "  → " .. _("Follow global"),
        callback = function()
            self:setDocOverride(nil)
        end,
    })

    table.insert(items, {
        text = "─────────────",
        enabled = false,
    })

    table.insert(items, {
        text = _("About"),
        callback = function()
            self:showAbout()
        end,
    })

    return items
end

function Dither256:getCurrentDocKey()
    if self.ui and self.ui.document and self.ui.document.file then
        return self.ui.document.file
    end
    return nil
end

function Dither256:setDocOverride(value)
    local doc_key = self:getCurrentDocKey()
    if doc_key then
        if value == nil then
            self.doc_overrides[doc_key] = nil
        else
            self.doc_overrides[doc_key] = value
        end
        self:saveSettings()

        local status = _("Follow global")
        if value == true then status = _("Force enable")
        elseif value == false then status = _("Force disable") end
        self:showMessage(_("Current document set to: ") .. status)

        local UIManager = require("ui/uimanager")
        UIManager:setDirty("all", "partial")
    end
end

function Dither256:showMessage(msg)
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    UIManager:show(InfoMessage:new{
        title = _("256-level grayscale dither"),
        text = msg,
    })
end

function Dither256:showAbout()
    localize.setup()
    local info = _("Floyd-Steinberg error diffusion algorithm") .. "\n" .. _("Optimizes e-ink display quality") .. "\n\n"

    local doc_key = self:getCurrentDocKey()
    if doc_key then
        info = info .. _("Current document: ") .. doc_key:match("([^/]+)$") .. "\n"

        local ext = doc_key:match("%.([^%.]+)$")
        if ext then
            ext = ext:lower()
            if ALWAYS_DITHER_FORMATS[ext] then
                info = info .. _("Format: ") .. ext:upper() .. _(" (comic/image)") .. "\n"
            end
        end

        local doc = self.ui.document
        if doc.getDrawnImagesStatistics then
            local img_count, img_coverage = doc:getDrawnImagesStatistics()
            if img_count and img_coverage then
                info = info .. _("Image count: ") .. (img_count or 0) .. "\n"
                info = info .. _("Coverage: ") .. string.format("%.2f", (img_coverage or 0) * 100) .. "%\n"
            end
        end
    else
        info = info .. _("No document open") .. "\n"
    end

    info = info .. "\n" .. (self.global_enabled and _("Global toggle: On") or _("Global toggle: Off"))
    if doc_key and self.doc_overrides[doc_key] ~= nil then
        if self.doc_overrides[doc_key] then
            info = info .. "\n" .. _("Current document: ") .. _("Force enable")
        else
            info = info .. "\n" .. _("Current document: ") .. _("Force disable")
        end
    end

    self:showMessage(info)
end

function Dither256:hookUpdateWindow()
    if self.hooked then return end

    local Device = require("device")
    local screen = Device.screen
    local mt = getmetatable(screen).__index

    self._orig_updateWindow = mt._updateWindow
    local self_ref = self

    mt._updateWindow = function(s)
        if self_ref:shouldDither() then
            self_ref:ditherBB(s.bb)
        end
        return self._orig_updateWindow(s)
    end

    self.hooked = true
    dbg("已启用抖动")
end

function Dither256:unhookUpdateWindow()
    if not self.hooked then return end

    local Device = require("device")
    local screen = Device.screen
    local mt = getmetatable(screen).__index

    if self._orig_updateWindow then
        mt._updateWindow = self._orig_updateWindow
        self._orig_updateWindow = nil
    end

    self.hooked = false
    dbg("已禁用抖动")
end

function Dither256:shouldDither()
    -- 检测UI弹出状态，避免UI抖动（优先级最高，强制启用也不抖UI）
    if self:isUIVisible() then return false end

    local doc_key = self:getCurrentDocKey()

    -- 检查当前文档的覆盖设置
    if doc_key and self.doc_overrides[doc_key] ~= nil then
        return self.doc_overrides[doc_key]
    end

    -- 检查全局设置
    if not self.global_enabled then return false end
    if not self.ui then return false end
    if not self.ui.document then return false end

    -- 检查文件格式：漫画/图片格式直接启用
    if doc_key then
        local ext = doc_key:match("%.([^%.]+)$")
        if ext then
            ext = ext:lower()
            if ALWAYS_DITHER_FORMATS[ext] then
                return true
            end
        end
    end

    -- 使用KOReader的图片检测
    local doc = self.ui.document
    if doc.getDrawnImagesStatistics then
        local img_count, img_coverage = doc:getDrawnImagesStatistics()
        if img_count and img_coverage and img_coverage >= IMAGE_COVERAGE_THRESHOLD then
            return true
        end
    end

    return false
end

function Dither256:isUIVisible()
    -- 使用更可靠的方法检测UI是否可见
    local UIManager = require("ui/uimanager")

    -- 检查widget/窗口栈深度
    -- 栈深度大于1说明有UI覆盖在文档上（菜单、对话框等）
    -- 新版KOReader使用 _window_stack，旧版本使用 _widget_stack
    local stack = UIManager._window_stack or UIManager._widget_stack
    if stack and #stack > 1 then
        return true
    end

    -- 检查是否有全屏widget（旧版本KOReader的字段）
    if UIManager.fullscreen then
        return true
    end

    return false
end

function Dither256:ditherBB(bb)
    if not bb then return end

    local w = bb:getWidth()
    local h = bb:getHeight()

    local STEP = 255 / 15
    local curr_err = ffi.new("int[?]", w)
    local next_err = ffi.new("int[?]", w)
    ffi.fill(curr_err, w * ffi.sizeof("int"), 0)
    ffi.fill(next_err, w * ffi.sizeof("int"), 0)

    for y = 0, h - 1 do
        for x = 0, w - 1 do
            local pixel = bb:getPixel(x, y)
            local gray = math.floor(0.299 * pixel.r + 0.587 * pixel.g + 0.114 * pixel.b)
            gray = gray + curr_err[x]
            local new_gray = math.floor(gray / STEP + 0.5) * STEP
            if new_gray < 0 then new_gray = 0 end
            if new_gray > 255 then new_gray = 255 end
            local err = gray - new_gray
            pixel.r = new_gray
            pixel.g = new_gray
            pixel.b = new_gray
            bb:setPixel(x, y, pixel)
            if x + 1 < w then curr_err[x + 1] = curr_err[x + 1] + math.floor(err * 7 / 16) end
            if y + 1 < h then
                if x - 1 >= 0 then next_err[x - 1] = next_err[x - 1] + math.floor(err * 3 / 16) end
                next_err[x] = next_err[x] + math.floor(err * 5 / 16)
                if x + 1 < w then next_err[x + 1] = next_err[x + 1] + math.floor(err * 1 / 16) end
            end
        end
        ffi.copy(curr_err, next_err, w * ffi.sizeof("int"))
        ffi.fill(next_err, w * ffi.sizeof("int"), 0)
    end
end

function Dither256:saveSettings()
    local f = io.open(self.settings_path, "w")
    if f then
        f:write("return {\n")
        f:write("  global_enabled = " .. tostring(self.global_enabled) .. ",\n")
        f:write("  doc_overrides = {\n")
        for k, v in pairs(self.doc_overrides) do
            local file = io.open(k, "r")
            if file then
                file:close()
                f:write(string.format('    ["%s"] = %s,\n', k, tostring(v)))
            end
        end
        f:write("  },\n")
        f:write("}\n")
        f:close()
        dbg("保存设置完成")
    else
        dbg("ERROR: 无法写入设置文件")
    end
end

function Dither256:loadSettings()
    local f = io.open(self.settings_path, "r")
    if f then
        local content = f:read("*all")
        f:close()
        if content:find("global_enabled = true") then
            self.global_enabled = true
        else
            self.global_enabled = false
        end
        self.doc_overrides = {}
        for path, enabled in content:gmatch('%["(.-)"%]%s*=%s*(true)') do
            local file = io.open(path, "r")
            if file then
                file:close()
                self.doc_overrides[path] = true
            end
        end
        for path, enabled in content:gmatch('%["(.-)"%]%s*=%s*(false)') do
            local file = io.open(path, "r")
            if file then
                file:close()
                self.doc_overrides[path] = false
            end
        end
        dbg("加载设置完成")
    else
        self.global_enabled = false
        self.doc_overrides = {}
        dbg("设置文件不存在，使用默认值")
    end
end

return Dither256
