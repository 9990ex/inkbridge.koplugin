-- SPDX-License-Identifier: GPL-3.0-only
-- 正文 CSS 注入与夜间反色补偿裁自 Euphoriyy / Appearance 1.9.0：
-- https://github.com/Euphoriyy/appearance.koplugin
-- book/background_color.lua、book/font_color.lua、book/book.lua、lib/common.lua。
-- 2026-11-28 墨桥改编：仅保留 EPUB/TXT 两色；手动彩屏开关、校验与原生增强入口。
-- 完整来源及改动见本目录 THIRD_PARTY_NOTICES.md；许可见安装包根目录 LICENSE。
local Skin = {}
Skin.DEVICE_SETTING = "inkbridge_color_device"
Skin.SETTING = "inkbridge_reading_skin"
Skin.presets = {
    { name = "纸白", background = "#FFFFFF", foreground = "#000000" },
    { name = "米纸", background = "#E8E0D0", foreground = "#2B241C" },
    { name = "浅绿", background = "#DCE8D5", foreground = "#253025" },
    { name = "夜读", background = "#20242A", foreground = "#D8CCB8" },
}

function Skin.isColorDevice()
    return G_reader_settings:readSetting(Skin.DEVICE_SETTING) == true
end

function Skin.normalizeHex(value)
    if type(value) ~= "string" then return nil end
    local hex = value:match("^%s*#?(%x%x%x%x%x%x)%s*$")
    return hex and ("#" .. hex:upper()) or nil
end

local function invert(hex)
    return string.format("#%02X%02X%02X", 255 - tonumber(hex:sub(2, 3), 16),
        255 - tonumber(hex:sub(4, 5), 16), 255 - tonumber(hex:sub(6, 7), 16))
end

local function grayscale(hex)
    return hex:sub(2, 3) == hex:sub(4, 5) and hex:sub(4, 5) == hex:sub(6, 7)
end

-- Appearance 在加载 main.lua 时就安装绘制钩子，禁用但未重启时也不能叠加。
function Skin.hasConflict()
    return package.loaded["book/background_color"] ~= nil
        or package.loaded["book/font_color"] ~= nil
end

function Skin.isSupported(ui)
    return ui ~= nil and ui.rolling ~= nil and ui.document ~= nil
        and ui.document.provider == "crengine"
end

function Skin.palette(night)
    local raw = G_reader_settings:readSetting(Skin.SETTING)
    local value = type(raw) == "table" and raw[night and "night" or "day"]
    if type(value) ~= "table" then return nil end
    local bg, fg = Skin.normalizeHex(value.background), Skin.normalizeHex(value.foreground)
    if not bg or not fg or bg == fg then return nil end
    return { background = bg, foreground = fg }
end

-- 保存的是最终显示色；按 Appearance 的独立夜间色路径抵消屏幕反色。
function Skin.cssHex(hex, night, doc)
    if night then
        hex = invert(hex)
        -- 首次 getCssText 早于 ReaderTypeset 应用图像设置，不能把原型的默认 true 当作实例实际状态。
        local images = rawget(doc, "_nightmode_images")
        if images == nil then
            local configured = doc.configurable and doc.configurable.nightmode_images
            if configured ~= nil then images = configured == 1
            else images = doc._nightmode_images end
        end
        if images and not grayscale(hex) then hex = invert(hex) end
    end
    return hex
end

function Skin.css(ui, night)
    if not Skin.isColorDevice() or Skin.hasConflict() or not Skin.isSupported(ui) then return "" end
    local palette = Skin.palette(night)
    if not palette then return "" end
    return "\n/* InkBridge reading colors */\nbody { background-color: "
        .. Skin.cssHex(palette.background, night, ui.document) .. " !important; color: "
        .. Skin.cssHex(palette.foreground, night, ui.document) .. " !important; }\n"
end

function Skin.refresh(ui)
    if not Skin.isSupported(ui) then return end
    local Event = require("ui/event")
    if ui.document.resetCallCache then ui.document:resetCallCache() end
    ui:handleEvent(Event:new("ApplyStyleSheet"))
    ui:handleEvent(Event:new("RedrawCurrentView"))
    require("ui/uimanager"):setDirty(ui, "full")
end

function Skin.install()
    if not Skin.isColorDevice() or Skin.hasConflict() then return false end
    local Style = require("apps/reader/modules/readerstyletweak")
    if Style._inkbridge_reading_skin then return true end
    local Screen = require("device").screen
    local UIManager = require("ui/uimanager")
    local ReaderUI = require("apps/reader/readerui")
    local Typeset = require("apps/reader/modules/readertypeset")
    local original_css = Style.getCssText
    Style.getCssText = function(self, ...)
        local original = original_css(self, ...)
        local colors = Skin.css(self.ui, Screen.night_mode)
        if colors == "" then return original end
        return (original or "") .. colors
    end
    -- 沿用 Appearance 的两个刷新点；仅在墨桥当前接管正文时工作。
    local function refreshActive(ui)
        if Skin.isColorDevice() and not Skin.hasConflict() and (Skin.palette(false) or Skin.palette(true)) then
            Skin.refresh(ui)
        end
    end
    local original_night = UIManager.ToggleNightMode
    UIManager.ToggleNightMode = function(self, ...)
        original_night(self, ...)
        refreshActive(ReaderUI.instance)
    end
    local original_images = Typeset.onToggleNightmodeImages
    Typeset.onToggleNightmodeImages = function(self, ...)
        local result = original_images(self, ...)
        if Screen.night_mode then refreshActive(self.ui) end
        return result
    end
    Style._inkbridge_reading_skin = true
    return true
end

function Skin.setColorDevice(on, ui)
    G_reader_settings:saveSetting(Skin.DEVICE_SETTING, on == true)
    if on then Skin.install() end
    -- 关闭时也立即撤下当前正文 CSS，配色保留供重新勾选后使用。
    Skin.refresh(ui)
end

function Skin.apply(background, foreground, night, ui)
    if not Skin.isColorDevice() then return false, "请先在高级设置勾选“彩屏设备”。" end
    if Skin.hasConflict() then return false, "请先停用 Appearance 并完整重启 KOReader，再使用墨桥阅读配色。" end
    background, foreground = Skin.normalizeHex(background), Skin.normalizeHex(foreground)
    if not background or not foreground then return false, "请输入六位十六进制颜色，例如 #E8E0D0。" end
    if background == foreground then return false, "背景色与文字色不能相同。" end
    local old = G_reader_settings:readSetting(Skin.SETTING)
    local saved = {}
    for _, key in ipairs({ "day", "night" }) do
        if type(old) == "table" and type(old[key]) == "table" then
            saved[key] = { background = old[key].background, foreground = old[key].foreground }
        end
    end
    saved[night and "night" or "day"] = { background = background, foreground = foreground }
    Skin.install()
    G_reader_settings:saveSetting(Skin.SETTING, saved)
    Skin.refresh(ui)
    return true
end

function Skin.reset(ui)
    G_reader_settings:delSetting(Skin.SETTING)
    Skin.refresh(ui)
end

function Skin.showNative(ui)
    if not Skin.isSupported(ui) or not ui.config or not ui.config.onShowConfigMenu then return false end
    -- 找原生对比度页签，不抄 gamma 索引、不另存字体参数。
    for index, panel in ipairs(ui.config.options or {}) do
        for _, option in ipairs(panel.options or {}) do
            if option.name == "font_gamma" then ui.config.last_panel_index = index end
        end
    end
    ui.config:onShowConfigMenu()
    return true
end

function Skin.menu(plugin)
    return require("inkbridge_reading_skin_ui").menu(plugin)
end

return Skin
