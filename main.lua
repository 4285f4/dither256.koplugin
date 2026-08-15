--[[
256阶灰度抖动插件 - v14
检测UI弹出状态，避免UI抖动
FFI 直写 blitbuffer + 查表消除除法，显著提升抖动速度
--]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffi = require("ffi")
local bit = require("bit")
local _ = require("gettext")
local localize = require("localize")

local band = bit.band
local lshift = bit.lshift
local rshift = bit.rshift

ffi.cdef[[
int __android_log_print(int prio, const char* tag, const char* fmt, ...);
]]

local android_log_print
do
    -- 桌面/无 Android 环境下该符号不存在，解析失败时 dbg 退化为空操作
    local ok, fn = pcall(function() return ffi.C.__android_log_print end)
    if ok then
        android_log_print = fn
    end
end

local function dbg(msg)
    if android_log_print then
        android_log_print(3, "Dither256", "%s", msg)
    end
end

-- 图片覆盖率阈值
local IMAGE_COVERAGE_THRESHOLD = 0.075

-- KOReader blitbuffer 类型 (ffi/blitbuffer.lua)
local TYPE_BB8 = 1
local TYPE_BB8A = 2
local TYPE_BBRGB16 = 3
local TYPE_BBRGB24 = 4
local TYPE_BBRGB32 = 5

-- 像素级图像检测：统计渲染后屏幕中"中间调"像素占比。
-- 纯文本页几乎全为纯白/纯黑（含抗锯齿边缘），图像页（照片/漫画灰度/扫描页）中间调占比高。
-- 仅用于 KOReader 没有逐页图片统计的文档后端（mupdf 的 PDF/CBZ、单张图片等）。
local IMAGE_MIDTONE_THRESHOLD = 0.05
local MIDTONE_LO = 24
local MIDTONE_HI = 231
local MIDTONE_SAMPLE_STEP = 8

-- 漫画压缩包格式（仅用于"漫画页强制全刷"功能）：
-- 这类文档每页都是整图，KOReader 的"每章/有插图刷新"对其无效（见源码分析），只能靠全刷消残影。
local COMIC_FORMATS = {
    cbz = true, cbr = true, cbt = true, cb7 = true,
}

-- 预计算查找表，消除每像素的除法（ARM 上除法很慢）
-- 必须用 FFI 数组而非 Lua 表：FFI 数组可用 cdata 键直接索引且能被 JIT 跟踪
local ERR_OFFSET = 2048
local ERR_RANGE = ERR_OFFSET * 2
local LEVEL_TBL = ffi.new("int16_t[?]", ERR_RANGE)
local E7_TBL = ffi.new("int16_t[?]", ERR_RANGE)
local E5_TBL = ffi.new("int16_t[?]", ERR_RANGE)
local E3_TBL = ffi.new("int16_t[?]", ERR_RANGE)
local E1_TBL = ffi.new("int16_t[?]", ERR_RANGE)
for i = 0, ERR_RANGE - 1 do
    local e = i - ERR_OFFSET
    local lvl = math.floor((e + 8) / 17)
    if lvl < 0 then lvl = 0 elseif lvl > 15 then lvl = 15 end
    LEVEL_TBL[i] = lvl * 17
    E7_TBL[i] = math.floor(e * 7 / 16)
    E5_TBL[i] = math.floor(e * 5 / 16)
    E3_TBL[i] = math.floor(e * 3 / 16)
    E1_TBL[i] = math.floor(e / 16)
end
local LUMA_R = ffi.new("double[256]")
local LUMA_G = ffi.new("double[256]")
local LUMA_B = ffi.new("double[256]")
for v = 0, 255 do
    LUMA_R[v] = v * 0.299
    LUMA_G[v] = v * 0.587
    LUMA_B[v] = v * 0.114
end
local LUMA_R16 = ffi.new("double[32]")
local LUMA_G16 = ffi.new("double[64]")
local LUMA_B16 = ffi.new("double[32]")
for v = 0, 31 do
    local e = lshift(v, 3) + rshift(v, 2)
    LUMA_R16[v] = e * 0.299
    LUMA_B16[v] = e * 0.114
end
for v = 0, 63 do
    LUMA_G16[v] = (lshift(v, 2) + rshift(v, 4)) * 0.587
end

local Dither256 = WidgetContainer:extend{
    name = "dither256",
    is_doc_only = false,
    hooked = false,
    settings_path = "/sdcard/koreader/dither256_settings.lua",
    global_enabled = false,
    comic_full_refresh = false,
    setdirty_hooked = false,
    doc_overrides = {},
}

function Dither256:init()
    localize.setup()
    self:loadSettings()
    if jit.opt and jit.opt.start then
        pcall(jit.opt.start, "hotloop=150", "maxmcode=8192")
        dbg("jit.opt: hotloop=150 maxmcode=8192")
    end

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    if self.global_enabled then
        self:hookUpdateWindow()
    end

    if self.comic_full_refresh then
        self:hookSetDirty()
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
        text = _("Force full refresh on CBZ/CBR/CBT/CB7 pages"),
        checked_func = function() return self.comic_full_refresh end,
        help_text = _("KOReader's per-chapter and on-image-page full refresh options only work for EPUB (CRe). Comic archives (CBZ/CBR/CBT/CB7) are full-page images, so without this option partial refresh will leave ghosting. When enabled, every comic page turn performs a full refresh. EPUB, PDF and the file manager are not affected."),
        callback = function()
            self.comic_full_refresh = not self.comic_full_refresh
            self:saveSettings()
            if self.comic_full_refresh then
                self:hookSetDirty()
                self:showMessage(_("Comic pages will get a full refresh every page turn"))
            else
                self:unhookSetDirty()
                self:showMessage(_("Comic full refresh disabled"))
            end
        end,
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

        local doc = self.ui.document
        if doc then
            if doc.provider_name then
                info = info .. _("Engine: ") .. doc.provider_name .. "\n"
            end
            if doc.getDrawnImagesStatistics then
                local img_count, img_coverage = doc:getDrawnImagesStatistics()
                if img_count and img_coverage then
                    info = info .. _("Image count: ") .. (img_count or 0) .. "\n"
                    info = info .. _("Coverage: ") .. string.format("%.2f", (img_coverage or 0) * 100) .. "%\n"
                end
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
        if self_ref:shouldDither(s.bb) then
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

-- 插件实例是否仍挂在一个"活着的"阅读器上。
-- KOReader 里阅读器关闭后插件实例不会被清理，其闭包钩子仍残留，
-- 用 ReaderUI 对话框是否仍在窗口栈中来判断，避免误伤文件管理器/其它书籍。
function Dither256:isCurrentReader()
    if not self.dialog then return false end
    local UIManager = require("ui/uimanager")
    local stack = UIManager._window_stack
    if stack then
        for i = 1, #stack do
            local entry = stack[i]
            if entry and entry.widget == self.dialog then
                return true
            end
        end
    end
    return false
end

-- 漫画文档（CBZ 等）每页都是整图，KOReader 的"每章/有插图时刷新"只对 CRE(EPUB) 有效，
-- 这里把漫画文档翻页的 partial 刷新提升为 full，消除残影，且不影响 EPUB 的原生全刷设置。
function Dither256:shouldForceFullRefresh()
    if not self.comic_full_refresh then return false end
    if not self:isCurrentReader() then return false end
    if self:isUIVisible() then return false end
    local doc_key = self:getCurrentDocKey()
    if not doc_key then return false end
    local ext = doc_key:match("%.([^%.]+)$")
    if not ext or not COMIC_FORMATS[ext:lower()] then return false end
    return true
end

function Dither256:hookSetDirty()
    if self.setdirty_hooked then return end
    local UIManager = require("ui/uimanager")
    self._orig_setDirty = UIManager.setDirty
    local self_ref = self
    UIManager.setDirty = function(self, widget, refreshtype, refreshregion, refreshdither)
        -- 只提升"整屏 partial 刷新"（翻页/平移/缩放），带区域的 UI 局部刷新不动
        if refreshtype == "partial" and refreshregion == nil
            and widget == self_ref.dialog
            and self_ref:shouldForceFullRefresh() then
            refreshtype = "full"
            dbg("comic: partial -> full refresh")
        end
        return self_ref._orig_setDirty(self, widget, refreshtype, refreshregion, refreshdither)
    end
    self.setdirty_hooked = true
    dbg("已启用漫画页强制全刷")
end

function Dither256:unhookSetDirty()
    if not self.setdirty_hooked then return end
    local UIManager = require("ui/uimanager")
    UIManager.setDirty = self._orig_setDirty
    self._orig_setDirty = nil
    self.setdirty_hooked = false
    dbg("已禁用漫画页强制全刷")
end

function Dither256:isTopDithered()
    local UIManager = require("ui/uimanager")
    local stack = UIManager._window_stack or UIManager._widget_stack
    if stack and #stack > 1 then
        local top_entry = stack[#stack]
        if top_entry and top_entry.widget and top_entry.widget.dithered then
            return true
        end
    end
    return false
end

function Dither256:shouldDither(bb)
    -- 检测UI弹出状态，避免UI抖动（优先级最高，强制启用也不抖UI）
    -- 但 ImageViewer 等主动声明 dithered 的全屏 widget 视为"内容"而非"UI"
    local top_is_dithered = false
    if self:isUIVisible() then
        if self:isTopDithered() then
            top_is_dithered = true
        else
            return false
        end
    end

    local doc_key = self:getCurrentDocKey()

    -- 检查当前文档的覆盖设置
    if doc_key and self.doc_overrides[doc_key] ~= nil then
        return self.doc_overrides[doc_key]
    end

    -- 检查全局设置
    if not self.global_enabled then return false end
    if not self.ui then return false end
    if not self.ui.document then return false end

    -- ImageViewer 在顶层时 CRE 统计已过时，直接做像素检测
    if top_is_dithered then
        return self:hasImageContent(bb)
    end

    local doc = self.ui.document

    -- CRE（EPUB/FB2/TXT 等）：用 KOReader 自带的逐页图片覆盖率（免费、精确）。
    -- 该统计只有 crengine 会填充（mupdf/picdocument 恒为 0,0），按 provider 区分。
    if doc.provider == "crengine" and doc.getDrawnImagesStatistics then
        local _, img_coverage = doc:getDrawnImagesStatistics()
        if img_coverage and img_coverage >= IMAGE_COVERAGE_THRESHOLD then
            return true
        end
        -- CRE 纯文本页（无图或覆盖率不足）：不抖动
        return false
    end

    -- 其它文档（PDF/CBZ/单张图片等）：KOReader 无逐页图片统计，
    -- 按渲染后像素的中间调占比判断是否为图像页（每 8px 采样，约 1-2ms）。
    -- 文本页几乎无中间调 → 不抖；漫画/照片/扫描页 → 抖。
    return self:hasImageContent(bb)
end

function Dither256:hasImageContent(bb)
    if not bb or not bb.data then return false end
    local btype = bb:getType()
    local bpp
    if btype == TYPE_BBRGB32 then
        bpp = 4
    elseif btype == TYPE_BBRGB24 then
        bpp = 3
    elseif btype == TYPE_BBRGB16 or btype == TYPE_BB8A then
        bpp = 2
    elseif btype == TYPE_BB8 then
        bpp = 1
    else
        return false
    end
    local data = ffi.cast("uint8_t*", bb.data)
    local stride = tonumber(bb.stride)
    local w = bb.w
    local h = bb.h
    local count = 0
    local total = 0
    local step = MIDTONE_SAMPLE_STEP
    local lo = MIDTONE_LO
    local hi = MIDTONE_HI
    for y = 0, h - 1, step do
        local row = y * stride
        for x = 0, w - 1, step do
            local off = row + x * bpp
            local r, g, b
            if bpp == 4 or bpp == 3 then
                r = data[off]
                g = data[off + 1]
                b = data[off + 2]
            elseif btype == TYPE_BB8A then
                local v = data[off] + lshift(data[off + 1], 8)
                r = band(v, 0xFF)
                g = r
                b = r
            elseif bpp == 2 then -- RGB565
                local v = data[off] + lshift(data[off + 1], 8)
                r = band(rshift(v, 11), 0x1F) * 8
                g = band(rshift(v, 5), 0x3F) * 4
                b = band(v, 0x1F) * 8
            else -- BB8
                local v = data[off]
                r = v
                g = v
                b = v
            end
            local luma = 0.299 * r + 0.587 * g + 0.114 * b
            if luma >= lo and luma <= hi then
                count = count + 1
            end
            total = total + 1
        end
    end
    return total > 0 and count / total >= IMAGE_MIDTONE_THRESHOLD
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
    local t0 = os.clock()
    local used_fast = self:fastDither(bb)
    if not used_fast then
        self:slowDither(bb)
    end
    local dt = (os.clock() - t0) * 1000
    local js = tostring(jit.status()):gsub("\n", ";")
    local tc = ""
    if jit.util and jit.util.tracecount then
        tc = " TC=" .. jit.util.tracecount()
    end
    dbg(string.format("dither %s w=%d h=%d type=%d rot=%d inv=%d %.1fms JIT=%s%s GC=%.1fMB",
        used_fast and "FAST" or "SLOW",
        bb:getWidth(), bb:getHeight(),
        bb:getType(), bb:getRotation(), bb:getInverse(),
        dt, js, tc, collectgarbage("count") / 1024))
end

function Dither256:fastDither(bb)
    if bb.data == nil then return false end
    local bbtype = bb:getType()
    if bbtype == TYPE_BB8 then
        self:_ditherGray8(bb)
        return true
    elseif bbtype == TYPE_BB8A then
        self:_ditherGray8A(bb)
        return true
    elseif bbtype == TYPE_BBRGB16 then
        self:_ditherRGB16(bb)
        return true
    elseif bbtype == TYPE_BBRGB24 then
        self:_ditherRGB24(bb)
        return true
    elseif bbtype == TYPE_BBRGB32 then
        self:_ditherRGB32(bb)
        return true
    end
    return false
end

function Dither256:_ensureErrorBuffers(w)
    if self._err_w ~= w then
        self._curr_err = ffi.new("int[?]", w)
        self._next_err = ffi.new("int[?]", w)
        self._err_w = w
    end
    local isz = ffi.sizeof("int")
    ffi.fill(self._curr_err, w * isz, 0)
    ffi.fill(self._next_err, w * isz, 0)
end

function Dither256:_ditherRGB32(bb)
    -- 强制调用边界：本函数禁用 JIT（每次被解释器调用，开销可忽略），
    -- 实际循环在 _ditherLoopRGB32 里自成独立 trace，
    -- 避免被 KOReader 渲染大 trace 内联卷入重录风暴（风暴时抖动不再被解释执行）。
    if not self._rgb32_off and jit.off then
        self._rgb32_off = true
        pcall(jit.off, Dither256._ditherRGB32)
    end
    local w = bb:getWidth()
    local h = bb:getHeight()
    if w < 1 or h < 1 then return end
    -- 字节指针逐通道读写：只写前 3 字节（保留 alpha/高位字节），
    -- 快速路径实测比 uint32+位运算快 ~10%，语义与 slowDither 一致
    local data = ffi.cast("uint8_t*", bb.data)
    local stride = tonumber(bb.stride)
    local rowstep = stride
    local rot = bb:getRotation()
    local inverse = bb:getInverse() == 1
    local bw = bb.w
    local bh = bb.h
    local step
    if rot == 1 then
        step = rowstep
    elseif rot == 2 then
        step = -4
    elseif rot == 3 then
        step = -rowstep
    else
        step = 4
    end
    self:_ensureErrorBuffers(w)
    local curr_err = self._curr_err
    local next_err = self._next_err
    self:_ditherLoopRGB32(data, rowstep, step, rot, inverse, bw, bh,
        w, h, w - 1, h - 1, curr_err, next_err)
end

function Dither256:_ditherLoopRGB32(data, rowstep, step, rot, inverse, bw, bh,
        w, h, wm1, hm1, curr_err, next_err)
    local floor = math.floor
    local isz = ffi.sizeof("int")
    for y = 0, h - 1 do
        local base
        if rot == 1 then
            base = (bw - 1 - y) * 4
        elseif rot == 2 then
            base = rowstep * (bh - 1 - y) + (bw - 1) * 4
        elseif rot == 3 then
            base = y * 4 + rowstep * (bh - 1)
        else
            base = rowstep * y
        end
        local p = data + base
        for x = 0, w - 1 do
            local r = tonumber(p[0])
            local g = tonumber(p[1])
            local b = tonumber(p[2])
            local gray = floor(0.299 * r + 0.587 * g + 0.114 * b)
            if inverse then gray = 255 - gray end
            gray = gray + curr_err[x]
            local level = floor((gray + 8) / 17)
            if level < 0 then
                level = 0
            elseif level > 15 then
                level = 15
            end
            local new_gray = level * 17
            local err = gray - new_gray
            if inverse then new_gray = 255 - new_gray end
            p[0] = new_gray
            p[1] = new_gray
            p[2] = new_gray
            if x < wm1 then
                curr_err[x + 1] = curr_err[x + 1] + floor(err * 7 / 16)
            end
            if y < hm1 then
                if x > 0 then
                    next_err[x - 1] = next_err[x - 1] + floor(err * 3 / 16)
                end
                next_err[x] = next_err[x] + floor(err * 5 / 16)
                if x < wm1 then
                    next_err[x + 1] = next_err[x + 1] + floor(err * 1 / 16)
                end
            end
            p = p + step
        end
        ffi.copy(curr_err, next_err, w * isz)
        ffi.fill(next_err, w * isz, 0)
    end
end

function Dither256:_ditherRGB16(bb)
    local w = bb:getWidth()
    local h = bb:getHeight()
    if w < 1 or h < 1 then return end
    local data = ffi.cast("uint16_t*", bb.data)
    local stride = tonumber(bb.stride)
    local rot = bb:getRotation()
    local inverse = bb:getInverse() == 1
    local bw = bb.w
    local bh = bb.h
    local rowstep16 = rshift(stride, 1)
    local step
    if rot == 1 then
        step = rowstep16
    elseif rot == 2 then
        step = -1
    elseif rot == 3 then
        step = -rowstep16
    else
        step = 1
    end
    self:_ensureErrorBuffers(w)
    local curr_err = self._curr_err
    local next_err = self._next_err
    local wm1 = w - 1
    local hm1 = h - 1
    local isz = ffi.sizeof("int")
    local level_tbl = LEVEL_TBL
    local e7 = E7_TBL
    local e5 = E5_TBL
    local e3 = E3_TBL
    local e1 = E1_TBL
    local lr16 = LUMA_R16
    local lg16 = LUMA_G16
    local lb16 = LUMA_B16
    local err_offset = ERR_OFFSET
    local err_max = ERR_RANGE - 1

    for y = 0, h - 1 do
        local base
        if rot == 1 then
            base = data + (bw - 1 - y)
        elseif rot == 2 then
            base = data + rowstep16 * (bh - 1 - y) + (bw - 1)
        elseif rot == 3 then
            base = data + rowstep16 * (bh - 1) + y
        else
            base = data + rowstep16 * y
        end
        local p = base
        for x = 0, w - 1 do
            local v = p[0]
            local gray = math.floor(lr16[rshift(v, 11)] + lg16[band(rshift(v, 5), 0x3F)] + lb16[band(v, 0x1F)])
            if inverse then gray = 255 - gray end
            local ge = gray + curr_err[x]
            local idx = ge + err_offset
            if idx < 0 then idx = 0 elseif idx > err_max then idx = err_max end
            local new_gray = level_tbl[idx]
            local err = ge - new_gray
            if inverse then new_gray = 255 - new_gray end
            local g5 = rshift(new_gray, 3)
            local g6n = rshift(new_gray, 2)
            p[0] = lshift(g5, 11) + lshift(g6n, 5) + g5
            local eidx = err + err_offset
            if eidx < 0 then eidx = 0 elseif eidx > err_max then eidx = err_max end
            if x < wm1 then
                curr_err[x + 1] = curr_err[x + 1] + e7[eidx]
            end
            if y < hm1 then
                if x > 0 then
                    next_err[x - 1] = next_err[x - 1] + e3[eidx]
                end
                next_err[x] = next_err[x] + e5[eidx]
                if x < wm1 then
                    next_err[x + 1] = next_err[x + 1] + e1[eidx]
                end
            end
            p = p + step
        end
        ffi.copy(curr_err, next_err, w * isz)
        ffi.fill(next_err, w * isz, 0)
    end
end

function Dither256:_ditherRGB24(bb)
    local w = bb:getWidth()
    local h = bb:getHeight()
    if w < 1 or h < 1 then return end
    local data = ffi.cast("uint8_t*", bb.data)
    local stride = tonumber(bb.stride)
    local rot = bb:getRotation()
    local inverse = bb:getInverse() == 1
    local bw = bb.w
    local bh = bb.h
    self:_ensureErrorBuffers(w)
    local curr_err = self._curr_err
    local next_err = self._next_err
    local wm1 = w - 1
    local hm1 = h - 1
    local isz = ffi.sizeof("int")
    local level_tbl = LEVEL_TBL
    local e7 = E7_TBL
    local e5 = E5_TBL
    local e3 = E3_TBL
    local e1 = E1_TBL
    local luma_r = LUMA_R
    local luma_g = LUMA_G
    local luma_b = LUMA_B
    local err_offset = ERR_OFFSET
    local err_max = ERR_RANGE - 1

    for y = 0, h - 1 do
        local base, dx
        if rot == 1 then
            base = (bw - 1 - y) * 3
            dx = stride
        elseif rot == 2 then
            base = stride * (bh - 1 - y) + (bw - 1) * 3
            dx = -3
        elseif rot == 3 then
            base = y * 3 + stride * (bh - 1)
            dx = -stride
        else
            base = stride * y
            dx = 3
        end
        for x = 0, w - 1 do
            local off = base + x * dx
            local r = data[off]
            local g = data[off + 1]
            local b = data[off + 2]
            local gray = math.floor(luma_r[r] + luma_g[g] + luma_b[b])
            if inverse then gray = 255 - gray end
            local ge = gray + curr_err[x]
            local idx = ge + err_offset
            if idx < 0 then idx = 0 elseif idx > err_max then idx = err_max end
            local new_gray = level_tbl[idx]
            local err = ge - new_gray
            if inverse then new_gray = 255 - new_gray end
            data[off] = new_gray
            data[off + 1] = new_gray
            data[off + 2] = new_gray
            local eidx = err + err_offset
            if eidx < 0 then eidx = 0 elseif eidx > err_max then eidx = err_max end
            if x < wm1 then
                curr_err[x + 1] = curr_err[x + 1] + e7[eidx]
            end
            if y < hm1 then
                if x > 0 then
                    next_err[x - 1] = next_err[x - 1] + e3[eidx]
                end
                next_err[x] = next_err[x] + e5[eidx]
                if x < wm1 then
                    next_err[x + 1] = next_err[x + 1] + e1[eidx]
                end
            end
        end
        ffi.copy(curr_err, next_err, w * isz)
        ffi.fill(next_err, w * isz, 0)
    end
end

function Dither256:_ditherGray8(bb)
    local w = bb:getWidth()
    local h = bb:getHeight()
    if w < 1 or h < 1 then return end
    local data = ffi.cast("uint8_t*", bb.data)
    local stride = tonumber(bb.stride)
    local rot = bb:getRotation()
    local inverse = bb:getInverse() == 1
    local bw = bb.w
    local bh = bb.h
    self:_ensureErrorBuffers(w)
    local curr_err = self._curr_err
    local next_err = self._next_err
    local wm1 = w - 1
    local hm1 = h - 1
    local isz = ffi.sizeof("int")
    local level_tbl = LEVEL_TBL
    local e7 = E7_TBL
    local e5 = E5_TBL
    local e3 = E3_TBL
    local e1 = E1_TBL
    local err_offset = ERR_OFFSET
    local err_max = ERR_RANGE - 1

    for y = 0, h - 1 do
        local base, dx
        if rot == 1 then
            base = bw - 1 - y
            dx = stride
        elseif rot == 2 then
            base = stride * (bh - 1 - y) + (bw - 1)
            dx = -1
        elseif rot == 3 then
            base = y + stride * (bh - 1)
            dx = -stride
        else
            base = stride * y
            dx = 1
        end
        for x = 0, w - 1 do
            local off = base + x * dx
            local gray = data[off]
            if inverse then gray = 255 - gray end
            local ge = gray + curr_err[x]
            local idx = ge + err_offset
            if idx < 0 then idx = 0 elseif idx > err_max then idx = err_max end
            local new_gray = level_tbl[idx]
            local err = ge - new_gray
            if inverse then new_gray = 255 - new_gray end
            data[off] = new_gray
            local eidx = err + err_offset
            if eidx < 0 then eidx = 0 elseif eidx > err_max then eidx = err_max end
            if x < wm1 then
                curr_err[x + 1] = curr_err[x + 1] + e7[eidx]
            end
            if y < hm1 then
                if x > 0 then
                    next_err[x - 1] = next_err[x - 1] + e3[eidx]
                end
                next_err[x] = next_err[x] + e5[eidx]
                if x < wm1 then
                    next_err[x + 1] = next_err[x + 1] + e1[eidx]
                end
            end
        end
        ffi.copy(curr_err, next_err, w * isz)
        ffi.fill(next_err, w * isz, 0)
    end
end

function Dither256:_ditherGray8A(bb)
    local w = bb:getWidth()
    local h = bb:getHeight()
    if w < 1 or h < 1 then return end
    local data = ffi.cast("uint16_t*", bb.data)
    local stride = tonumber(bb.stride)
    local rot = bb:getRotation()
    local inverse = bb:getInverse() == 1
    local bw = bb.w
    local bh = bb.h
    local rowstep16 = rshift(stride, 1)
    local step
    if rot == 1 then
        step = rowstep16
    elseif rot == 2 then
        step = -1
    elseif rot == 3 then
        step = -rowstep16
    else
        step = 1
    end
    self:_ensureErrorBuffers(w)
    local curr_err = self._curr_err
    local next_err = self._next_err
    local wm1 = w - 1
    local hm1 = h - 1
    local isz = ffi.sizeof("int")
    local level_tbl = LEVEL_TBL
    local e7 = E7_TBL
    local e5 = E5_TBL
    local e3 = E3_TBL
    local e1 = E1_TBL
    local err_offset = ERR_OFFSET
    local err_max = ERR_RANGE - 1

    for y = 0, h - 1 do
        local base
        if rot == 1 then
            base = data + (bw - 1 - y)
        elseif rot == 2 then
            base = data + rowstep16 * (bh - 1 - y) + (bw - 1)
        elseif rot == 3 then
            base = data + rowstep16 * (bh - 1) + y
        else
            base = data + rowstep16 * y
        end
        local p = base
        for x = 0, w - 1 do
            local v = p[0]
            local gray = band(v, 0xFF)
            if inverse then gray = 255 - gray end
            local ge = gray + curr_err[x]
            local idx = ge + err_offset
            if idx < 0 then idx = 0 elseif idx > err_max then idx = err_max end
            local new_gray = level_tbl[idx]
            local err = ge - new_gray
            if inverse then new_gray = 255 - new_gray end
            p[0] = band(v, 0xFF00) + new_gray
            local eidx = err + err_offset
            if eidx < 0 then eidx = 0 elseif eidx > err_max then eidx = err_max end
            if x < wm1 then
                curr_err[x + 1] = curr_err[x + 1] + e7[eidx]
            end
            if y < hm1 then
                if x > 0 then
                    next_err[x - 1] = next_err[x - 1] + e3[eidx]
                end
                next_err[x] = next_err[x] + e5[eidx]
                if x < wm1 then
                    next_err[x + 1] = next_err[x + 1] + e1[eidx]
                end
            end
            p = p + step
        end
        ffi.copy(curr_err, next_err, w * isz)
        ffi.fill(next_err, w * isz, 0)
    end
end

function Dither256:slowDither(bb)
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
        f:write("  comic_full_refresh = " .. tostring(self.comic_full_refresh) .. ",\n")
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
        if content:find("comic_full_refresh = true") then
            self.comic_full_refresh = true
        else
            self.comic_full_refresh = false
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
        self.comic_full_refresh = false
        self.doc_overrides = {}
        dbg("设置文件不存在，使用默认值")
    end
end

return Dither256
