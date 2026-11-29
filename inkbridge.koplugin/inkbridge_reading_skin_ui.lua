-- 简化阅读配色菜单；渲染逻辑和来源见 inkbridge_reading_skin.lua。
local Skin = require("inkbridge_reading_skin")
local UIManager = require("ui/uimanager")
local Material = require("inkbridge_material")
local function notify(text)
    UIManager:show(Material.widget("infomessage"):new{ text = text })
end

local function customize(plugin, night, draft)
    local palette = Skin.palette(night) or (night
        and { background = "#000000", foreground = "#FFFFFF" }
        or { background = "#FFFFFF", foreground = "#000000" })
    local dialog
    dialog = Material.widget("multiinputdialog"):new{
        title = "自定义" .. (night and "夜间" or "日间") .. "正文配色",
        fields = {
            { description = "背景色（六位十六进制）", text = draft and draft[1] or palette.background, hint = "例如 #E8E0D0" },
            { description = "文字色（六位十六进制）", text = draft and draft[2] or palette.foreground, hint = "例如 #2B241C" },
        },
        buttons = {{
            { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
            { text = "应用", is_enter_default = true, callback = function()
                local fields = dialog:getFields()
                local ok, err = Skin.apply(fields[1], fields[2], night, plugin.ui)
                if ok then UIManager:close(dialog) else notify(err) end
            end },
        }},
    }
    function dialog:onSetDimensions()
        local fields = self:getFields()
        UIManager:close(self)
        UIManager:nextTick(function() customize(plugin, night, fields) end)
        return true
    end
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function colors(plugin, night)
    local items = {}
    for _, preset in ipairs(Skin.presets) do
        local p = preset
        items[#items + 1] = {
            text = p.name .. "（" .. p.background .. " / " .. p.foreground .. "）",
            short_text = p.name, help_text = "背景 " .. p.background .. "；文字 " .. p.foreground,
            checked_func = function()
                local current = Skin.palette(night)
                return current ~= nil and current.background == p.background and current.foreground == p.foreground
            end,
            callback = function()
                local ok, err = Skin.apply(p.background, p.foreground, night, plugin.ui)
                if not ok then notify(err) end
            end,
        }
    end
    items[#items + 1] = { text = "自定义背景色与文字色", callback = function() customize(plugin, night) end }
    return items
end

local M = {}
function M.menu(plugin)
    local items = {
        { text = "原生对比度与字重", help_text = "打开 KOReader 原生对比度页签，沿用原生保存及设为默认的操作。EPUB/TXT 可用。",
          enabled_func = function() return Skin.isSupported(plugin.ui) end,
          callback = function()
              if not Skin.showNative(plugin.ui) then notify("请先打开 EPUB 或 TXT 书籍。") end
          end },
    }
    if Skin.isColorDevice() then
        if Skin.hasConflict() then
            items[#items + 1] = { text = "检测到 Appearance 配色插件", callback = function()
                notify("请先停用 Appearance 并完整重启 KOReader，再使用墨桥阅读配色。")
            end }
        else
            items[#items + 1] = { text = "日间正文配色", sub_item_table_func = function() return colors(plugin, false) end }
            items[#items + 1] = { text = "夜间正文配色", sub_item_table_func = function() return colors(plugin, true) end }
            items[#items + 1] = { text = "恢复默认正文配色", help_text = "清除墨桥日间和夜间配色，恢复 KOReader 原本正文样式。",
                callback = function() Skin.reset(plugin.ui) end }
        end
    end
    return items
end
return M
