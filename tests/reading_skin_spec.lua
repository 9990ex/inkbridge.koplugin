-- 阅读配色：默认墨水屏、Appearance 裁剪逻辑、夜间刷新及原生配置委托。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function eq(label, actual, expected)
    if actual == expected then passed = passed + 1
    else failed = failed + 1; print("FAIL " .. label .. ": " .. tostring(actual) .. " ~= " .. tostring(expected)) end
end
local values, saves = {}, 0
G_reader_settings = {
    readSetting = function(_, k) return values[k] end,
    saveSetting = function(_, k, v) values[k] = v; saves = saves + 1 end,
    delSetting = function(_, k) values[k] = nil end,
}
local events, dirty, resets, night_calls, image_calls = {}, 0, 0, 0, 0
local screen = { night_mode = false }
local ui = { rolling = {}, document = { provider = "crengine", configurable = {},
    resetCallCache = function() resets = resets + 1 end },
    handleEvent = function(_, event) events[#events + 1] = event.name end }
local base_css = "p { margin: 0; }"
local style = { getCssText = function() return base_css end }
local reader = { instance = ui }
local manager = { setDirty = function() dirty = dirty + 1 end,
    ToggleNightMode = function(_, on) night_calls = night_calls + 1; screen.night_mode = on end }
local typeset = { onToggleNightmodeImages = function(self, on)
    image_calls = image_calls + 1; self.ui.document._nightmode_images = on; return "original"
end }
package.preload["apps/reader/modules/readerstyletweak"] = function() return style end
package.preload["apps/reader/modules/readertypeset"] = function() return typeset end
package.preload["apps/reader/readerui"] = function() return reader end
package.preload["device"] = function() return { screen = screen } end
package.preload["ui/uimanager"] = function() return manager end
package.preload["ui/event"] = function() return { new = function(_, name) return { name = name } end } end
local shown, dialog
manager.show = function(_, widget) shown = widget end
manager.close = function(_, widget) widget.closed = true end
manager.nextTick = function(_, callback) callback() end
package.preload["inkbridge_material"] = function() return { widget = function()
    return { new = function(_, options)
        options.onShowKeyboard = function(self) self.keyboard = true end
        options.getFields = function(self) return { self.fields[1].text, self.fields[2].text } end
        dialog = options
        return options
    end }
end } end
local Skin = require("inkbridge_reading_skin")
eq("默认墨水屏", Skin.isColorDevice(), false)
eq("默认不安装钩子", Skin.install(), false)
eq("默认原型保持", style._inkbridge_reading_skin, nil)
eq("默认不写设置", saves, 0)
for _, bad in ipairs({ "true", 1, "color" }) do
    values[Skin.DEVICE_SETTING] = bad
    eq("仅接受显式布尔真", Skin.isColorDevice(), false)
end
values[Skin.DEVICE_SETTING] = nil
eq("规范大小写", Skin.normalizeHex("  e8e0d0 "), "#E8E0D0")
for _, bad in ipairs({ "#FFF", "#GG0000", "#12345678", "#123456;", "#123456\nbody{}", "" }) do
    eq("拒绝非法颜色", Skin.normalizeHex(bad), nil)
end
eq("拒绝非字符串", Skin.normalizeHex({}), nil)
eq("墨水屏不能应用彩色", Skin.apply("#FFFFFF", "#000000", false, ui), false)
eq("墨水屏菜单仅原生增强", #Skin.menu({ ui = ui }), 1)
Skin.setColorDevice(true, ui)
eq("彩屏手动启用", Skin.isColorDevice(), true)
eq("启用不强加默认皮肤", Skin.palette(false), nil)
eq("启用安装 CSS 钩子", style._inkbridge_reading_skin, true)
eq("彩屏显示两时段和恢复", #Skin.menu({ ui = ui }), 4)
local wrapped = style.getCssText
Skin.install()
eq("不叠加包装", style.getCssText, wrapped)
local before = saves
eq("拒绝相同两色", Skin.apply("abcdef", "#ABCDEF", false, ui), false)
eq("相同两色不写入", saves, before)
eq("拒绝非法两色", Skin.apply("red", "#000000", false, ui), false)
eq("非法两色不写入", saves, before)
eq("日间保存成功", Skin.apply("e8e0d0", "#2b241c", false, ui), true)
eq("日间背景规范化", Skin.palette(false).background, "#E8E0D0")
eq("重置调用缓存", resets > 0, true)
eq("原生应用样式事件", events[#events - 1], "ApplyStyleSheet")
eq("原生清页缓存事件", events[#events], "RedrawCurrentView")
eq("请求全刷", dirty > 0, true)
local css = style.getCssText({ ui = ui })
eq("保留原样式", css:sub(1, 16), "p { margin: 0; }")
eq("日间 CSS 背景", css:find("#E8E0D0", 1, true) ~= nil, true)
local count = #events
manager:ToggleNightMode(true)
eq("夜间先调用原处理", night_calls, 1)
eq("未配置夜间也移除旧 CSS", #events, count + 2)
eq("夜间未配置原样透传", style.getCssText({ ui = ui }), "p { margin: 0; }")
eq("夜间保存成功", Skin.apply("#20242A", "#D8CCB8", true, ui), true)
eq("日间不受影响", Skin.palette(false).background, "#E8E0D0")
for _, row in ipairs({
    { "#20242A", false, false, "#20242A" },
    { "#20242A", false, true, "#20242A" },
    { "#20242A", true, false, "#DFDBD5" },
    { "#20242A", true, true, "#20242A" },
    { "#FFFFFF", false, false, "#FFFFFF" },
    { "#FFFFFF", false, true, "#FFFFFF" },
    { "#FFFFFF", true, false, "#000000" },
    { "#FFFFFF", true, true, "#000000" },
}) do
    eq("Appearance 夜间补偿矩阵", Skin.cssHex(row[1], row[2], { _nightmode_images = row[3] }), row[4])
end
eq("文档配置反色回退", Skin.cssHex("#20242A", true, { configurable = { nightmode_images = 1 } }), "#20242A")
eq("实际状态优于配置", Skin.cssHex("#20242A", true, { _nightmode_images = false, configurable = { nightmode_images = 1 } }), "#DFDBD5")
-- CreDocument 原型默认 true；冷启动首次读取 CSS 时，书籍图像设置还未应用到实例。
local cold_doc = setmetatable({ configurable = { nightmode_images = 0 } }, { __index = { _nightmode_images = true } })
eq("冷启动关闭图像反色使用书籍设置", Skin.cssHex("#20242A", true, cold_doc), "#DFDBD5")
eq("冷启动关闭图像反色的文字补偿", Skin.cssHex("#D8CCB8", true, cold_doc), "#273347")
cold_doc.configurable.nightmode_images = 1
eq("冷启动开启图像反色保留彩色", Skin.cssHex("#20242A", true, cold_doc), "#20242A")
cold_doc.configurable.nightmode_images = nil
eq("没有书籍设置仍用原型默认", Skin.cssHex("#20242A", true, cold_doc), "#20242A")
eq("夜间 CSS", style.getCssText({ ui = ui }):find("#DFDBD5", 1, true) ~= nil, true)
count = #events
eq("保留原图像反色返回值", typeset.onToggleNightmodeImages({ ui = ui }, true), "original")
eq("原图像反色处理调用", image_calls, 1)
eq("图像反色触发重绘", #events, count + 2)
eq("反色后的 CSS", style.getCssText({ ui = ui }):find("#20242A", 1, true) ~= nil, true)
eq("PDF 不注入", Skin.css({ document = { provider = "mupdf" }, paging = {} }, false), "")
eq("书库不注入", Skin.css({}, false), "")
Skin.setColorDevice(false, ui)
eq("关闭立即撤下 CSS", style.getCssText({ ui = ui }), "p { margin: 0; }")
eq("关闭保留配色", Skin.palette(true).foreground, "#D8CCB8")
eq("关闭隐藏彩色配置", #Skin.menu({ ui = ui }), 1)
base_css = nil
eq("关闭时保留原生无样式返回值", style.getCssText({ ui = ui }), nil)
Skin.setColorDevice(true, ui)
eq("无原生样式时仍能注入配色", type(style.getCssText({ ui = ui })), "string")
eq("不支持的文档保留原生无样式返回值", style.getCssText({ ui = {} }), nil)
base_css = "p { margin: 0; }"
eq("重新开启使用原色", Skin.palette(true).background, "#20242A")
package.loaded["book/background_color"] = {}
eq("检测 Appearance 钩子", Skin.hasConflict(), true)
eq("冲突时不注入 CSS", style.getCssText({ ui = ui }), "p { margin: 0; }")
before = saves
eq("冲突时禁止保存", Skin.apply("#FFFFFF", "#000000", false, ui), false)
eq("冲突不修改设置", saves, before)
eq("冲突只显示说明和原生入口", #Skin.menu({ ui = ui }), 2)
package.loaded["book/background_color"] = nil
package.loaded["book/font_color"] = {}
eq("字体单独接管也检测", Skin.hasConflict(), true)
package.loaded["book/font_color"] = nil
local called = 0
ui.config = { options = { { options = {} }, { options = { { name = "font_gamma" }, { name = "font_base_weight" } } } },
    onShowConfigMenu = function() called = called + 1 end }
before = saves
eq("原生入口成功", Skin.showNative(ui), true)
eq("定位原生对比度页签", ui.config.last_panel_index, 2)
eq("调用原生面板", called, 1)
eq("原生入口不改字体设置", saves, before)
eq("书库无原生面板", Skin.showNative({}), false)
eq("PDF 不误用 CRE 参数", Skin.showNative({ document = { provider = "mupdf" }, config = ui.config }), false)
local menus = Skin.menu({ ui = ui })
local day = menus[2].sub_item_table_func()
eq("四个预设加自定义", #day, 5)
day[2].callback()
eq("预设勾选正确", day[2].checked_func(), true)
day[5].callback()
eq("自定义同时输入两色", #dialog.fields, 2)
eq("背景色有常驻标签", dialog.fields[1].description, "背景色（六位十六进制）")
eq("文字色有常驻标签", dialog.fields[2].description, "文字色（六位十六进制）")
eq("自定义预填日间色", dialog.fields[1].text, "#E8E0D0")
local before_resize, resize_saves = dialog, saves
before_resize.fields[1].text = "ABCDEF"
before_resize.fields[2].text = "012345"
before_resize:onSetDimensions()
eq("尺寸变化关闭旧窗口", before_resize.closed, true)
eq("尺寸变化重建窗口", dialog ~= before_resize, true)
eq("重建保留背景草稿", dialog.fields[1].text, "ABCDEF")
eq("重建保留文字草稿", dialog.fields[2].text, "012345")
eq("调整尺寸不提前保存", saves, resize_saves)
local custom = dialog
custom.fields[1].text = "bad"
custom.buttons[1][2].callback()
eq("非法输入不关闭表单", custom.closed, nil)
custom.fields[1].text = "#EEEEDD"
custom.buttons[1][2].callback()
eq("有效输入关闭表单", custom.closed, true)
eq("自定义两色保存", Skin.palette(false).background, "#EEEEDD")
eq("自定义日间不改夜间", Skin.palette(true).background, "#20242A")
Skin.reset(ui)
eq("恢复清除日间", Skin.palette(false), nil)
eq("恢复清除夜间", Skin.palette(true), nil)
eq("恢复不关闭彩屏选项", Skin.isColorDevice(), true)
eq("恢复原 CSS", style.getCssText({ ui = ui }), "p { margin: 0; }")
values[Skin.SETTING] = { day = { background = "body{}", foreground = "#000000" } }
eq("损坏配置不注入", Skin.css(ui, false), "")
print(string.format("\n合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
