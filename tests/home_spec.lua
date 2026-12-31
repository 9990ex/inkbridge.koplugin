-- 首页离线数据与生命周期回归；测试数据只在当前进程，不写入真实阅读设置。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, yes)
    if yes then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end
local values = {}
G_reader_settings = {
    readSetting = function(_, k) return values[k] end,
    saveSetting = function(_, k, v) values[k] = v end,
    delSetting = function(_, k) values[k] = nil end,
}
local History = require("inkbridge_home_history")
check("空设置", #History.load().books == 0)
check("拒绝缺文件", not History.add(nil, { text_anchor = "正文" }))
check("拒绝缺正文", not History.add("a", {}))
check("拒绝空白", not History.add("a", { text_anchor = " \n" }))
check("加入正文", History.add("a", { text_anchor = "真实的第一条正文", updated_at = 100, anchor_skip = 2 }, "静读天下", 200, "id"))
check("首页续读保留段尾借字数", History.load().books[1].records[1].anchor_skip == 2)
check("保留原时间", History.load().books[1].records[1].time == 100)
check("记录读取时间", History.load().books[1].records[1].observed_at == 200)
check("短锚点只显示续读部分", History.anchorText("银夜云空茶。", 2) == "云空茶。")
History.add("tail.epub", { text_anchor = "银夜云空茶。", anchor_skip = 2 }, "静读天下", 201, "id")
History.add("tail.epub", { text_anchor = "银夜云空茶。", anchor_skip = 3 }, "静读天下", 202, "id")
check("同一短锚点的不同续读字不共用旧预览", #History.load().books[1].records == 2)
check("超范围云端时间按缺失处理", History.add("bad-time", {
    text_anchor = "包含错误时间的正文", updated_at = 1e99,
}, "墨桥", 200, "id") and History.load().books[1].records[1].time == nil)
History.add("local-delete", { text_anchor = "本地缓存一" }, "墨桥", 300, "id")
local selected_record = History.load().books[1].records[1]
History.add("local-delete", { text_anchor = "本地缓存二" }, "静读天下", 301, "id")
check("只删除选中的单条本地缓存", History.remove_record("local-delete", "id", selected_record)
    and #History.load().books[1].records == 1
    and History.load().books[1].records[1].text == "本地缓存二")
check("本地缓存引用已变化时拒绝删除", not History.remove_record("local-delete", "id", selected_record))
local bad_time_label, bad_time_is_original = History.format_time({ time = 1e99, observed_at = 200 })
check("旧缓存异常时间安全回退读取时间", bad_time_label == os.date("%m-%d %H:%M", 200)
    and bad_time_is_original == false)
local no_time_label = History.format_time({ time = -math.huge, observed_at = 1e99 })
check("两个时间都异常时仍能安全显示", no_time_label == os.date("%m-%d %H:%M", os.time()))
local old = values[History.KEY]
History.add("a", { text_anchor = "第二条正文" }, "墨桥", 201, "id")
check("设置不可变", #old.books[1].records == 1)
History.add("a", { text_anchor = "第二条正文" }, "墨桥", 202, "id")
check("同来源正文去重", #History.load().books[1].records == 2)
History.add("a", { text_anchor = "第二条正文" }, "静读天下", 203, "id")
check("不同来源保留", #History.load().books[1].records == 3)
History.add("a", { text_anchor = "第四条正文" }, "静读天下", 204, "id")
check("只保留三条", #History.load().books[1].records == 3)
check("最新读取排首位", History.load().books[1].records[1].text == "第四条正文")
check("缺时间不伪造", History.load().books[1].records[1].time == nil)
History.add("a", { text_anchor = "新版原书正文" }, "静读天下", 205, "id2", "退回前一段")
check("换版清旧记录", #History.load().books[1].records == 1)
check("退段说明保留", History.load().books[1].records[1].note == "退回前一段")
History.add("a", { text_anchor = string.rep("中", 161) }, "墨桥", 206, "id2")
check("UTF8 截断完整", History.load().books[1].records[1].text == string.rep("中", 160))
for i = 1, 30 do History.add("file" .. i, { text_anchor = "正文" }, "墨桥", i, "id") end
check("总量有界", #History.load().books == 24)
local recent = History.recent({
    false, { file = "file1", dim = true }, { file = "file30" }, { file = "file30" },
    { file = "absent" }, { file = "new-book" }, { file = "file29" }, { file = "file28" },
}, function(f) return f ~= "absent" end)
check("三本去重并排除丢失", #recent == 3)
check("按阅读顺序而非同步顺序", recent[1].file == "file30" and recent[2].file == "new-book")
check("无历史不伪造片段", #recent[2].records == 0)
local cache_before = values[History.KEY]
values[History.KEY] = { version = 1, books = { { file = "bad-cache", records = true } } }
check("损坏的正文缓存不会导致首页崩溃", #History.recent({ { file = "bad-cache" } })[1].records == 0)
check("损坏的正文缓存可以重新采集", History.add("bad-cache", { text_anchor = "重新采集的正文" }))
values[History.KEY] = cache_before
values[History.KEY] = { version = 999, books = {} }
check("未知版本安全留空", #History.load().books == 0)
for book = 1, 3 do
    for record = 1, 3 do
        History.add("nine" .. book, { text_anchor = "正文" .. record, updated_at = record }, "墨桥", 50, "id")
    end
end
local nine = History.recent({ { file = "nine1" }, { file = "nine2" }, { file = "nine3" } })
check("三书各三条共九条", #nine == 3 and #nine[1].records + #nine[2].records + #nine[3].records == 9)
History.add("nine1", { text_anchor = "更旧的远端正文", updated_at = 0 }, "墨桥", 200, "id")
check("晚下载的旧进度不挤掉新记录", History.recent({ { file = "nine1" } })[1].records[3].time == 1)
values[History.KEY] = nil
check("observe 无书安全", not History.observe({}, {}, "墨桥"))
package.preload.inkbridge_state = function() return { book_id = function() return "id" end } end
check("observe 入库", History.observe({ ui = { document = { file = "real.epub" } } },
    { text_anchor = "真实采集的正文片段" }, "静读天下"))
local before_conflict = values[History.KEY]
check("错版进度不能替换本机历史", not History.observe({ ui = { document = { file = "real.epub" } } },
    { book_id = "other", text_anchor = "新版正文片段" }, "墨桥") and values[History.KEY] == before_conflict)
check("关书上传回调使用采集时的书籍快照", History.observe({ ui = {} }, {
    book_file = "closed.epub", book_id = "closed-id", text_anchor = "关书前采集的真实正文",
}, "墨桥 · 本机上传", "closed.epub", "closed-id"))
local closed_book = History.load().books[1]
check("文档关闭后仍缓存到原书且保留原身份",
    closed_book.file == "closed.epub" and closed_book.book_id == "closed-id"
        and closed_book.records[1].text == "关书前采集的真实正文")
local original_save = G_reader_settings.saveSetting
G_reader_settings.saveSetting = function() error("磁盘错误") end
check("缓存异常不破坏同步", not History.observe({ ui = { document = { file = "a" } } },
    { text_anchor = "正文" }, "墨桥"))
G_reader_settings.saveSetting = original_save

local Home = require("inkbridge_home")
check("显示标题移除扩展名和站点括注", Home.displayTitle("雪中悍刀行 (Z-Library).epub") == "雪中悍刀行")
check("显示标题保留作者和版本", Home.displayTitle("绍宋 (精修版) (榴弹怕水) (z-library.sk, 1lib.sk).EPUB")
    == "绍宋 (精修版) (榴弹怕水)")
check("显示标题清理方括号来源", Home.displayTitle("示例书 [Z-Library].txt") == "示例书")
check("显示标题合并下划线空白", Home.displayTitle("雪中悍刀行__ (烽火戏诸侯).TXT") == "雪中悍刀行 (烽火戏诸侯)")
check("显示标题保留普通括注", Home.displayTitle("作品 (上卷) [修订版].pdf") == "作品 (上卷) [修订版]")
check("标题清理不吃普通句点", Home.displayTitle("作品4.0.mobi") == "作品4.0")
check("空标题有兜底", Home.displayTitle(nil) == "未命名书籍" and Home.displayTitle("   ") == "未命名书籍")
local library_name, library_format = Home.libraryFilename("绍宋 (Z-Library).EPUB")
check("书库保留原扩展名并标明格式", library_name == "绍宋.EPUB" and library_format == "EPUB")
check("其他格式不重复附加扩展名", Home.libraryFilename("作品.azw3") == "作品.azw3")
values.start_with = "last"
Home.setAuto(true)
check("启用首页切换文件管理器", values.start_with == "filemanager" and values[Home.AUTO])
Home.setAuto(true)
Home.setAuto(false)
check("重复启用不覆盖原设置", values.start_with == "last")
values.start_with = nil
Home.setAuto(true); Home.setAuto(false)
check("原无设置正确恢复", values.start_with == nil)
Home.setAuto(true); values.start_with = "history"; Home.setAuto(false)
check("不覆盖用户后来修改", values.start_with == "history")

-- 原生控件契约桩：只实现实际存在的 API，捕获页面生命周期和正文跳转。
local scheduled, shown, next_ticks, buttons = {}, {}, {}, {}
local close_refresh, full_dirty, closed_widget
local registered_zones
local Widget = {}
function Widget:extend(proto) return setmetatable(proto or {}, { __index = self }) end
function Widget:new(o)
    o = setmetatable(o or {}, { __index = self })
    if o.init then o:init() end
    return o
end
function Widget:getSize() return { w = self.width or 400, h = 35 } end
function Widget:resetLayout() self.layout_reset_children = #self end
function Widget:setText(s) self.text = s end
function Widget:registerTouchZones(zones) registered_zones = zones end
local UI = {
    show = function(_, w) shown[#shown + 1] = w end,
    close = function(_, w, refresh) closed_widget = w; close_refresh = refresh; if w.onCloseWidget then w:onCloseWidget() end end,
    nextTick = function(_, fn) next_ticks[#next_ticks + 1] = fn end,
    setDirty = function(_, _, refresh, region) if refresh == "ui" and region == nil then full_dirty = true end end,
    unschedule = function(_, fn) scheduled[fn] = nil end,
    scheduleIn = function(_, delay, fn) scheduled[fn] = delay end,
}
package.preload["ui/uimanager"] = function() return UI end
package.preload["ui/widget/inputdialog"] = function() return Widget:extend{
    onShowKeyboard = function() end, getInputText = function(self) return self.input end } end
for _, name in ipairs({
    "ui/widget/container/inputcontainer", "ui/widget/container/framecontainer", "ui/widget/verticalgroup",
    "ui/widget/verticalspan", "ui/widget/textwidget", "ui/widget/textboxwidget",
    "ui/gesturerange", "ui/geometry",
    "ui/widget/infomessage", "ui/widget/buttondialog", "ui/widget/touchmenu", "ui/widget/confirmbox",
    "ui/widget/horizontalgroup", "ui/widget/horizontalspan", "ui/widget/linewidget",
    "ui/widget/container/centercontainer", "ui/widget/container/leftcontainer", "ui/widget/textviewer",
    "ui/widget/container/topcontainer",
    "ui/widget/iconwidget", "ui/widget/focusmanager",
    "ui/widget/pathchooser", "ui/widget/menu",
}) do package.preload[name] = function() return Widget end end
package.preload["ui/widget/container/scrollablecontainer"] = function()
    error("固定首页不得重新引入滚动容器")
end
package.preload["ui/widget/button"] = function()
    return Widget:extend{ init = function(self) buttons[#buttons + 1] = self end }
end
package.preload["ui/widget/buttontable"] = function()
    return Widget:extend{ init = function(self) for _, row in ipairs(self.buttons) do
        for _, b in ipairs(row) do buttons[#buttons + 1] = b end
    end end }
end
package.preload["ui/font"] = function() return { getFace = function(_, name, size) return { name = name, size = size } end } end
package.preload["ffi/blitbuffer"] = function() return {
    COLOR_WHITE = "white", COLOR_BLACK = "black", COLOR_GRAY = "gray", COLOR_DARK_GRAY = "darkgray",
} end
package.preload["device"] = function() return {
    input = { group = { Back = "Back" } },
    isTouchDevice = function() return true end,
    screen = { getWidth = function() return 454 end, getHeight = function() return 721 end,
        scaleBySize = function(_, n) return n end },
} end
G_defaults = { readSetting = function(_, key)
    if key == "DTAP_ZONE_MENU" then return { x = 0, y = 0, w = 1, h = 1 / 8 } end
    if key == "DTAP_ZONE_MENU_EXT" then return { x = 1 / 4, y = 0, w = 2 / 4, h = 1 / 5 } end
end }
package.preload["libs/libkoreader-lfs"] = function() return { attributes = function(f) return f ~= "gone" and "file" or nil end } end
local readhistory = { hist = {
    { file = "real.epub" }, { file = "new.epub" }, { file = "third.epub" },
} }
function readhistory:getIndexByFile(file)
    for i, item in ipairs(self.hist) do if item.file == file then return i end end
end
function readhistory:removeItem(item, index)
    table.remove(self.hist, index)
    self.removed_file = item.file
end
package.preload["readhistory"] = function() return readhistory end
History.add("real.epub", { text_anchor = "较早的同步正文", updated_at = 1 }, "墨桥", 1, "id")
History.add("real.epub", { text_anchor = "更早的同步正文", updated_at = 0 }, "墨桥", 0, "id")
History.add("third.epub", { text_anchor = "第三本书的最新摘录", updated_at = 1 }, "墨桥", 1, "third-id")
local after_open, opened
package.preload["apps/reader/readerui"] = function() return {
    showReader = function(_, file, _, _, _, cb) opened = file; after_open = cb end,
} end
local jumped
package.preload.inkbridge_webdav = function() return {
    confirm_jump = function(plugin, remote, opts) jumped = { plugin, remote, opts } end,
} end
local native_homes, native_arg = 0
local native_menu_swipes, native_menu_taps = 0, 0
local metadata_readonly = true
local plugin = { version = require("_meta").version, ui = { menu = {
    onTapShowMenu = function(_, ges)
        if ges.pos then native_menu_taps = native_menu_taps + 1; return true end
    end,
    onSwipeShowMenu = function(_, ges)
    if ges.direction == "south" then native_menu_swipes = native_menu_swipes + 1; return true end
    end,
}, bookinfo = { getDocProps = function(_, file, props, no_open)
    metadata_readonly = metadata_readonly and no_open == true and props == nil
    if file == "real.epub" then return { display_title = "主书名 (Z-Library).epub", authors = "作者甲\n作者乙" } end
    return {}
end }, onHome = function(_, arg)
    native_homes = native_homes + 1; native_arg = arg; return "native-home"
end }, _sync_menu = function() return {} end, _display_menu = function() return {} end,
    web_admin = function(self, refresh) self.refresh_books = refresh end,
    _dashboard_menu = function() return {} end,
    show_sync_status = function(self) self.status_calls = (self.status_calls or 0) + 1 end,
    check_update = function(self) self.update_calls = (self.update_calls or 0) + 1 end,
    _about_menu = function() return {} end }
Home.attach(plugin)
check("默认不抢启动", #next_ticks == 0)
check("关闭首页时保留原生Home返回值", plugin.ui:onHome("original") == "native-home")
check("关闭首页保留原参数", native_homes == 1 and native_arg == "original")
local routed_home = plugin.ui.onHome
Home.attach(plugin)
check("重复attach不层叠Home补丁", plugin.ui.onHome == routed_home)
Home.setAuto(true)
Home.attach(plugin)
check("启用延迟显示", #next_ticks == 1)
local fs = require("libs/libkoreader-lfs")
local attributes, redundant = fs.attributes, 0
fs.attributes = function(file, ...)
    if file == "new.epub" or file == "third.epub" then redundant = redundant + 1 end
    return attributes(file, ...)
end
table.remove(next_ticks, 1)()
fs.attributes = attributes
check("阅读首页首本有效后不再检查其他历史文件", redundant == 0)
local page = Home.instance
check("创建首页", page and #shown == 1)
check("首页注册KOReader原生顶部菜单触摸区域", registered_zones and #registered_zones == 2
    and registered_zones[1].screen_zone.ratio_h == 1 / 8)
registered_zones[1].handler({ direction = "south" })
check("首页顶部下滑转交原生菜单处理器", native_menu_swipes == 1)
check("其他方向不伪装成下拉菜单", registered_zones[1].handler({ direction = "north" }) == nil
    and native_menu_swipes == 1)
check("工具栏点击不触发原生菜单", registered_zones[1].ges == "swipe" and registered_zones[2].ges == "swipe")
check("全屏不透明避免原生书库透出", page[1].background == "white")
check("打开首页显式全屏刷新", full_dirty == true)
check("分钟刷新而非秒刷新", scheduled[page.tick] and scheduled[page.tick] > 0 and scheduled[page.tick] <= 60)
Home.show(plugin)
check("不重复创建首页", #shown == 1)
page:onSuspend()
page.tick()
check("休眠停止时钟", scheduled[page.tick] == nil)
page:onResume()
check("唤醒恢复时钟", scheduled[page.tick] ~= nil)
local function button(label)
    local page = Home.instance
    local trigger = ({["WebDAV"]=page.source_button, ["本地"]=page.source_button,
        ["全部书籍"]=page.options_button})[label]
    if trigger then
        trigger.callback()
        for _, item in ipairs(shown[#shown].item_table) do if item.text == label then return item end end
        return
    end
    for i = #buttons, 1, -1 do if buttons[i].text == label or buttons[i].accessibility_label == label then return buttons[i] end end
end
local function findText(widget, value)
    if widget.text == value then return widget end
    for _, child in ipairs(widget) do
        local found = findText(child, value)
        if found then return found end
    end
end
check("首页使用当前文件名而非内部旧标题", findText(page[1], "real") ~= nil
    and findText(page[1], "主书名") == nil)
check("首页元数据读取禁止打开文档", metadata_readonly)
check("正在阅读独立只展示一本", #page.book_sections == 1 and page.view == "reading")
check("首页收紧时钟并保留三次阅读", #page.home_regions == 3
    and page.home_region_height == math.floor((721 - 16 - 8 - 70 - 96) / 2)
    and #page.book_sections[1].record_rows == 3)
check("首页第一段显示离线农历", findText(page.home_regions[1], require("inkbridge_calendar").format()) ~= nil)
local reading_metrics = page.layout_metrics
check("底部常驻导航使用48触控区", page.tabs.reading.height == 48 and reading_metrics.navigation_y == 721 - 8 - 48)
local function sameNavigation(p, ref)
    local width = ref.layout_metrics.width
    if #p.navigation ~= 4 or p[1].padding_bottom ~= ref[1].padding_bottom
            or p.layout_metrics.navigation_y ~= ref.layout_metrics.navigation_y then return false end
    local total = 0
    for i, key in ipairs({ "reading", "library", "history", "settings" }) do
        local item = p.tabs[key]
        if p.navigation[i] ~= item or item.width ~= ref.tabs[key].width or item.height ~= 48
                or math.abs(item.width - width / 4) >= 1 then return false end
        total = total + item.width
    end
    return total == width
end
check("阅读页底栏四等分并用尽可用宽度", sameNavigation(page, page))
check("首页卡片宽度与页面内容边界一致", page.home_regions[2].dimen.w == 454 - 32
    and page.home_regions[3].dimen.w == 454 - 32)
check("没有章节信息时明确占位", findText(page.content, "章节未记录") ~= nil)
check("最新摘录留在首页", findText(page.content, "真实采集的正文片段") ~= nil)
check("三条记录全部直显不再折叠", findText(page.content, "较早的同步正文") ~= nil
    and findText(page.content, "更早的同步正文") ~= nil)
check("其他书不混入正在阅读", findText(page.content, "第三本书的最新摘录") == nil)
check("正在阅读保留书名", findText(page[1], "real").face.size == 25)
check("长摘录截断并保留溢出提示", findText(page[1], "真实采集的正文片段").height_overflow_show_ellipsis == true)
check("首页操作移除粗边框", button("刷新记录").bordersize == 0 and button("继续阅读  ›").bordersize == 0)
button("同步记录 · 3").callback()
local history_viewer = shown[#shown]
check("完整历史含最新和旧摘录", history_viewer.text:find("真实采集的正文片段", 1, true)
    and history_viewer.text:find("较早的同步正文", 1, true) and history_viewer.text:find("更早的同步正文", 1, true))
check("完整历史保留原始书名", history_viewer.text:find("real.epub", 1, true) ~= nil)
check("完整历史为每条记录保留打开入口", #history_viewer.buttons_table[1] == 3)
check("查看记录暂停时钟", scheduled[page.tick] == nil)
UI:close(history_viewer)
check("关闭记录恢复时钟", scheduled[page.tick] ~= nil)
check("首页完全移除滚动容器", page.cropping_widget == nil)
check("首页按钮反馈绑定当前首页", page.tabs.reading.show_parent == page and button("继续阅读  ›").show_parent == page)
check("当前书固定三个记录位置", #page.book_sections[1].record_rows == 3)
check("补齐记录后失效原生栏目布局缓存", page.book_sections[1].layout_reset_children == #page.book_sections[1]
    )
check("四个常驻入口直接可见", button("阅读") and button("书库") and button("历史") and button("设置"))
check("固定首页反复点击当前页签不崩溃", pcall(function()
    for _ = 1, 3 do button("阅读").callback() end
end))
button("设置").callback()
check("设置打开暂停时钟", scheduled[page.tick] == nil)
UI:close(shown[#shown])
check("关闭设置恢复时钟", scheduled[page.tick] ~= nil)
button("设置").callback()
check("首页设置直接显示版本", shown[#shown].title == "墨桥设置 · v" .. plugin.version)
for i, name in ipairs({ "界面布局", "启动或关书时显示首页", "阅读显示", "锁屏看板", "同步设置",
    "同步状态", "文件管理器", "Web 后台", "检查更新", "关于墨桥" }) do
    check("设置按用途配对：" .. name, shown[#shown].buttons[i][1].text == name)
end
shown[#shown].buttons[5][1].callback()
check("同步设置使用独立图标菜单", shown[#shown].material and shown[#shown].title == "同步设置")
check("设置子菜单保留首页并暂停时钟", Home.instance == page and scheduled[page.tick] == nil)
shown[#shown]:onClose()
check("设置子菜单返回设置图标面板", shown[#shown].material and shown[#shown].title == "墨桥设置 · v" .. plugin.version)
for _, item in ipairs({ {1, "界面布局"}, {3, "阅读显示"}, {4, "锁屏看板"}, {10, "关于墨桥"} }) do
    shown[#shown].buttons[item[1]][1].callback()
    check("设置直达" .. item[2], shown[#shown].title == item[2] and not scheduled[page.tick])
    shown[#shown]:onClose()
    check(item[2] .. "返回原设置", shown[#shown].title == "墨桥设置 · v" .. plugin.version)
end
check("查看版本不会联网", not plugin.update_calls and not plugin.status_calls)
shown[#shown].buttons[6][1].callback()
check("同步状态只打开一次", plugin.status_calls == 1 and not plugin.update_calls)
button("设置").callback()
shown[#shown].buttons[9][1].callback()
check("检查更新直接调用一次", plugin.update_calls == 1 and scheduled[page.tick] ~= nil)
button("设置").callback()
local web = shown[#shown].buttons[8][1]
check("首页设置提供 Web 后台", web.text == "Web 后台")
web.callback()
check("直接打开统一后台并传入书库刷新动作", type(plugin.refresh_books)=="function")
check("退出事件关闭首页并让原生退出继续处理", page.onExit and page:onExit() == nil
    and Home.instance == nil and scheduled[page.tick] == nil and close_refresh == false)
if Home.instance then page:leave() end
Home.show(plugin)
page = Home.instance
check("重启事件关闭首页并让原生重启继续处理", page.onRestart and page:onRestart() == nil
    and Home.instance == nil and scheduled[page.tick] == nil and close_refresh == false)
if Home.instance then page:leave() end
buttons = {}
Home.show(plugin)
page = Home.instance

-- 点击真实正文：先打开正确书籍，再走唯一锚点确认，不用比例兜底。
local content = page.content
local function findRow(widget, value)
    if widget.onHomeRecord and findText(widget, value) then return widget end
    for _, child in ipairs(widget) do
        local found = findRow(child, value)
        if found then return found end
    end
end
local row = findRow(content, "真实采集的正文片段")
check("有可点正文", row ~= nil)
row:onHomeRecord()
check("点击先打开所属书", opened == "real.epub")
check("离开首页停止时钟", Home.instance == nil and scheduled[page.tick] == nil)
check("关闭首页显式刷新书库", close_refresh == "ui")
after_open({ document = { file = opened } })
table.remove(next_ticks, 1)()
check("要求唯一全文命中", jumped and jumped[2].require_unique_text == true)
check("重放不制造新历史", jumped and jumped[3].home_replay == true)
jumped = nil
after_open({ document = { file = "other.epub" } })
table.remove(next_ticks, 1)()
check("异书不跳转", jumped == nil)
require("inkbridge_state").book_id = function() return "new-id" end
after_open({ document = { file = opened } })
table.remove(next_ticks, 1)()
check("换版不跳转", jumped == nil)
do
    buttons = {}; Home.show(plugin); opened = nil
    findRow(Home.instance.content, "真实采集的正文片段"):onHomeRecord()
    check("首页原书换版时在打开前停止记录跳转", not opened and Home.instance ~= nil)
    UI:close(shown[#shown]); Home.instance:leave()
end
buttons = {}
Home.show(plugin)
button("书库").callback()
check("未配置目录时默认打开本地书库页", Home.instance.view == "library"
    and Home.instance.library_data.source == "local" and not Home.instance.library_data.loading)
check("书库提供来源菜单", Home.instance.source_button.text == "本地书库 ▾")
check("未配置目录不强制打开远端选择器", findText(Home.instance.content,
    "点击「选择目录」设置书籍文件夹。") ~= nil)
Home.instance:leave()
buttons = {}
check("原生房子入口已消费事件", plugin.ui:onHome() == true)
check("原生房子入口打开墨桥而非主目录", Home.instance and Home.instance.name == "inkbridge_home" and native_homes == 1)
Home.instance:leave()
Home.setAuto(false)
check("关闭功能即时恢复原生Home", plugin.ui:onHome("restored") == "native-home" and native_arg == "restored")

local sync_calls, sync_done = 0
local sync = { refresh = function(_, selected, cb)
    sync_calls = sync_calls + 1; sync_done = cb
    check("刷新只传首页最近三本", #selected <= 3 and selected[1].file == "real.epub")
end }
package.preload.inkbridge_home_sync = function() return sync end
buttons = {}
Home.show(plugin)
check("打开首页本身不后台读取", sync_calls == 0)
button("刷新记录").callback()
check("读取按钮接入真实补全模块", sync_calls == 1 and sync_done ~= nil)
local refreshing_page = Home.instance
sync_done(true, "读取完成")
check("读取完成重建当前首页", Home.instance ~= refreshing_page and Home.instance ~= nil)
Home.instance:leave()
buttons = {}; Home.show(plugin)
button("刷新记录").callback()
Home.instance:leave()
sync_done(true, "读取完成")
check("读取期间离开不强制重开首页", Home.instance == nil)

-- 折叠后的旧记录仍经过原书核对与唯一锚点确认。
buttons = {}; Home.show(plugin)
require("inkbridge_state").book_id = function() return "id" end
button("同步记录 · 3").callback()
history_viewer = shown[#shown]
history_viewer.buttons_table[1][2].callback()
check("旧记录入口打开原书并关闭首页", opened == "real.epub" and Home.instance == nil)
after_open({ document = { file = opened } })
table.remove(next_ticks, 1)()
check("旧记录不丢失安全重放语义", jumped and jumped[2].text_anchor == "较早的同步正文"
    and jumped[2].require_unique_text == true and jumped[3].home_replay == true)

-- 继续阅读只恢复本机位置，不暗中采用同步摘录。
buttons = {}; Home.show(plugin); jumped = nil
button("继续阅读  ›").callback()
after_open({ document = { file = opened } })
check("继续阅读不安排远端跳转", jumped == nil and #next_ticks == 0)

local hist = require("readhistory").hist
require("readhistory").hist = {}
buttons = {}; Home.show(plugin)
check("空书库保留单栏并展示阅读引导", #Home.instance.book_sections == 1
    and findText(Home.instance[1], "从书库打开书籍后显示在这里") ~= nil)
button("书库").callback()
check("空阅读历史也能进入本地目录书库", Home.instance.view == "library"
    and Home.instance.library_data.source == "local")
Home.instance:leave()
require("readhistory").hist = hist
local get_props = plugin.ui.bookinfo.getDocProps
plugin.ui.bookinfo.getDocProps = function() error("元数据损坏") end
buttons = {}; Home.show(plugin)
check("元数据读取异常安全退回文件名", findText(Home.instance[1], "real") ~= nil)
Home.instance:leave()
plugin.ui.bookinfo.getDocProps = get_props
local old_hist_file = require("readhistory").hist[1].file
require("readhistory").hist[1].file = "蛊真人.epub"
buttons = {}; Home.show(plugin)
check("文件改名后正在阅读展示新名称", findText(Home.instance.content, "蛊真人") ~= nil)
Home.instance:leave()
require("readhistory").hist[1].file = old_hist_file

-- 历史页完整可达，当前书独立，不受旧三本显示上限影响。
local saved_hist = require("readhistory").hist
require("readhistory").hist = {
    { file = "real.epub" }, { file = "new.epub" }, { file = "third.epub" },
    { file = "four.epub" }, { file = "five.epub" }, { file = "six.epub" }, { file = "seven.epub" },
}
buttons = {}; Home.show(plugin)
local reading_page = Home.instance
reading_page:leave()
buttons = {}; Home.show(plugin, "history")
page = Home.instance
check("历史记录独立页面", page ~= reading_page and page.view == "history")
check("历史与阅读底栏各按钮位置一致", sameNavigation(page, reading_page))
check("历史页头保留页码", findText(page[1][1][1], "1 / 2") ~= nil)
check("切换后旧页停止时钟", scheduled[reading_page.tick] == nil)
check("历史页排除正在阅读", #page.books == 3 and page.books[1].file == "new.epub"
    and findText(page.content, "real") == nil)
check("历史页展示其他书摘录", findText(page.content, "第三本书的最新摘录") ~= nil)
check("历史页每书保留三条位置", #page.book_sections == 3 and #page.book_sections[1].record_rows == 3)
button("管理书籍").callback()
local manage_dialog = shown[#shown]
check("历史书籍管理不提供整书删除", #manage_dialog.buttons == 2
    and manage_dialog.buttons[1][1].text == "查看同步记录")
manage_dialog.buttons[2][1].callback()
check("无同步历史的书保留空位", findText(page.book_sections[1], "暂无同步记录") ~= nil)
check("历史记录超过三本可翻页", page.history_pages == 2 and page.history_page == 1)
local next_page = button("下一页")
buttons = {}; next_page.callback()
page = Home.instance
check("历史下一页能访问全部其他书", page.history_page == 2 and page.books[1].file == "five.epub"
    and page.books[3].file == "seven.epub")
local current_page = page
button("下一页").callback()
check("历史末页不能越界", Home.instance == current_page)
do
    -- 与 InputContainer:onGesture 一致，即使 args 是 nil 也占第一参数。
    local function swipe(dir)
        local p = Home.instance
        return p:onTurnBooks(p.ges_events.TurnBooks.args, { ges = "swipe", direction = dir })
    end
    check("历史末页左滑不越界", swipe("west") and Home.instance == current_page)
    buttons = {}
    check("历史右滑回到第一页", swipe("east") and Home.instance.history_page == 1)
    check("历史首页右滑不越界", swipe("east") and Home.instance.history_page == 1)
    buttons = {}
    check("历史左滑到第二页", swipe("west") and Home.instance.history_page == 2)
end
local back_reading = button("阅读")
buttons = {}; back_reading.callback()
page = Home.instance
check("返回正在阅读仍是最近打开书", page.view == "reading" and #page.books == 1 and page.books[1].file == "real.epub")
page:leave()
buttons = {}; Home.show(plugin, "history", 2)
page = Home.instance
page:onSetDimensions()
table.remove(next_ticks, 1)()
check("尺寸变化保留历史页位置", Home.instance.view == "history" and Home.instance.history_page == 2)
Home.instance:onHomeBack()
check("历史物理返回回到正在阅读", Home.instance and Home.instance.view == "reading")
Home.instance:leave()
require("readhistory").hist = { { file = "real.epub" } }
buttons = {}; Home.show(plugin, "history")
check("只有当前书时历史明确为空", #Home.instance.books == 0 and #Home.instance.book_sections == 1
    and findText(Home.instance.content, "暂无其他阅读书籍") ~= nil)
Home.instance:leave()

readhistory.hist = { { file = "current.epub" }, { file = "local-target.epub" } }
History.add("local-target.epub", { text_anchor = "本机应保留的缓存" }, "墨桥", 400, "local-id")
check("逐条缓存管理不负责删除KOReader阅读历史", readhistory:getIndexByFile("local-target.epub") ~= nil)
require("readhistory").hist = saved_hist

-- 书库使用实际目录书目和自己的分页，不受正在阅读/旧历史页数量影响。
local displayed_id = string.rep("a", 32)
require("inkbridge_state").book_id = function() return displayed_id end
fs.symlinkattributes = function() return { mode = "file", size = 99, modification = 1, change = 2 } end
local library_books = {}
for i = 1, 25 do
    library_books[i] = { title = string.format("Book %02d.epub", i), file = "/books/book-" .. i .. ".epub",
        local_records = {}, cloud_records = {} }
end
local data = { source = "local", root = "/books", books = library_books, skipped = 0 }
local listing = require("inkbridge_library")
local original_entries, builds = listing.entries, 0
local calendar = require("inkbridge_calendar")
local recent_fn, calendar_fn, recent_calls, calendar_calls = History.recent, calendar.format, 0, 0
History.recent = function(...) recent_calls = recent_calls + 1; return recent_fn(...) end
calendar.format = function(...) calendar_calls = calendar_calls + 1; return calendar_fn(...) end
listing.entries = function(...) builds = builds + 1; return original_entries(...) end
local count_visible = 0
require("inkbridge_state").book_id = function() count_visible=count_visible+1; return displayed_id end
buttons = {}; Home.show(plugin, "library", 1, data)
page = Home.instance
check("未读书只核对当前可见行", count_visible == #page.library_rows and count_visible < #library_books)
check("目录书目直接显示在书库主体", #page.library_rows > 0 and page.library_rows[1] == library_books[1]
    and findText(page.content, "Book 01") ~= nil)
check("书库不调度不可见首页时钟", scheduled[page.tick] == nil)
check("书库按可用高度分页且不滚动", page.library_pages > 1 and page.cropping_widget == nil)
local per_page = #page.library_rows
button("书库").callback()
check("当前书库页签不重扫", Home.instance == page)
check("单行列表至少显示十本", per_page >= 10)
check("空手势与竖滑不翻页", not page:onTurnBooks(nil, nil) and not page:onTurnBooks(nil, {direction="north"})
    and Home.instance == page)
page:onTurnBooks(page.ges_events.TurnBooks.args, {ges="swipe", direction="west"})
check("左滑到第二页", Home.instance.library_page == 2)
check("旧页面的迟到手势不生效", not page:onTurnBooks(nil, {direction="east"}) and Home.instance.library_page == 2)
Home.instance:onTurnBooks({direction="west"}, {ges="swipe", direction="east"})
check("右滑回首页", Home.instance.library_page == 1)
check("单参手势仍可识别且首页不越界", Home.instance:onTurnBooks{direction="east"} and Home.instance.library_page == 1)
next_page = button("下一页"); buttons = {}; next_page.callback()
check("书库下一页不被旧历史页数截断", Home.instance.library_page == 2
    and Home.instance.library_rows[1] == library_books[per_page + 1])
check("连续滑动及按钮翻页只生成一次列表", builds == 1)
check("往返翻页不重复抽读已显示的书", count_visible == per_page + #Home.instance.library_rows)
check("书库初次显示和翻页不逐本读取历史", recent_calls == 0)
check("书库初次显示和翻页不计算农历", calendar_calls == 0)
History.recent, calendar.format = recent_fn, calendar_fn
page = Home.instance
page:onSetDimensions(); table.remove(next_ticks, 1)()
check("非翻页重建重新生成书目", builds == 2)
listing.entries = original_entries
check("书库尺寸改变保留来源目录和页码", Home.instance.library_page == 2
    and Home.instance.library_data == data)
Home.instance:leave()
buttons = {}; Home.show(plugin, "library", 1, data)
Home.instance.book_overflow[1].callback()
check("书库与阅读底栏各按钮位置一致", sameNavigation(Home.instance, reading_page))
check("书库在路径行显示页码和翻页按钮", Home.instance.breadcrumb[#Home.instance.breadcrumb][2] == Home.instance.library_pager
    and Home.instance.breadcrumb[#Home.instance.breadcrumb][1].accessibility_label == "上一页"
    and Home.instance.breadcrumb[#Home.instance.breadcrumb][3].accessibility_label == "下一页")
check("书库动作按钮统一48高度", Home.instance.source_button.height == 48 and Home.instance.options_button.height == 48
    and button("排序").height == 48 and Home.instance.book_overflow[1].height == 48)
check("书籍三点菜单是独立的48像素触控区", Home.instance.book_overflow[1].width == 48
    and Home.instance.book_overflow[1].accessibility_label == "书籍操作")
check("点击三点菜单保留书库且不打开阅读器", Home.instance.view == "library" and shown[#shown].material == true)
check("本地详情保留阅读及手动云端读取入口", shown[#shown].item_table[1].text == "打开书籍"
    and shown[#shown].item_table[6].text == "读取这本书的云端记录")
local detail = shown[#shown]
local managed_file = detail.item_table[2].text:sub(#"本地文件 · " + 1)
check("详情合并历史和同步记录并移除独立改名", detail.item_table[7].text == "阅读记录"
    and #detail.item_table == 8 and detail.item_table[3].text == "文件存留 · 正常")
check("详情提供文件属性", detail.item_table[8].text == "文件属性")
check("三点菜单直接提供删除文件与EPUB元数据", detail.item_table[4].text == "删除文件"
    and detail.item_table[5].text == "EPUB 元数据")
detail.item_table[4].callback()
local delete_options = shown[#shown]
check("直接删除仍先选择阅读数据处理方式", delete_options.title == "删除文件"
    and delete_options.buttons[1][1].text == "删除文件，保留阅读数据"
    and delete_options.buttons[2][1].text == "删除文件及本机阅读数据")
local Files = require("inkbridge_book_files")
local native_snapshot, native_delete = Files.snapshot, Files.delete
local delete_calls, delete_target, delete_purge = 0
Files.snapshot = function(file) return { file = file, id = require("inkbridge_state").book_id(file) } end
Files.delete = function(target, purge)
    delete_calls, delete_target, delete_purge = delete_calls + 1, target, purge
    return false, "测试删除拒绝，不修改文件"
end
delete_options.buttons[1][1].callback()
local deletion_confirm = shown[#shown]
check("直接删除先确认且不立即删除", delete_calls == 0 and deletion_confirm.ok_text == "确认删除"
    and deletion_confirm.text:find("保留本机阅读进度", 1, true) ~= nil)
UI:close(deletion_confirm)
check("关闭确认不调用文件删除", delete_calls == 0)
delete_options.buttons[2][1].callback()
deletion_confirm = shown[#shown]
check("删除阅读数据在确认中明确列出", deletion_confirm.text:find("同时删除本机阅读进度", 1, true) ~= nil
    and deletion_confirm.text:find("云端文件和记录不变", 1, true) ~= nil)
deletion_confirm.ok_callback()
check("确认后仅删除选中本地文件并传递数据选项", delete_calls == 1 and delete_target.file == managed_file and delete_purge == true)
UI:close(shown[#shown])
do
    local state, original = require("inkbridge_state"), require("inkbridge_state").book_id
    local replacement = displayed_id:sub(1,8) .. string.rep("b",24)
    state.book_id = function() return replacement end
    check("无历史的本地书也固定可见行身份", library_books[1].id == displayed_id)
    for i=1,2 do
        delete_options.buttons[i][1].callback()
        check("同名换书后不再进入删除确认"..i, shown[#shown].ok_text ~= "确认删除" and delete_calls == 1)
        UI:close(shown[#shown])
    end
    detail.item_table[3].callback(); local choice = shown[#shown]
    choice.buttons[1][1].callback()
    check("换书后不修改保留标记", not Files.kept(managed_file))
    Files.setKept(managed_file,false); UI:close(shown[#shown]); UI:close(choice)
    state.book_id = original
end
Files.snapshot, Files.delete = native_snapshot, native_delete
UI:close(delete_options)
local edited_file
package.loaded["inkbridge_book_metadata"] = { show = function(_, file) edited_file = file end }
detail.item_table[5].callback()
check("EPUB元数据入口只交付当前选中书籍", edited_file == managed_file)
package.loaded["inkbridge_book_metadata"] = nil
detail.item_table[7].callback()
check("未读书籍记录如实显示为空", #shown[#shown].record_items == 0 and shown[#shown].title == "阅读记录")
UI:close(shown[#shown])
detail.item_table[3].callback()
local retention = shown[#shown]
check("文件存留提供两种删除和保留入口", #retention.buttons == 4
    and retention.buttons[2][1].text == "删除文件，保留阅读数据")
retention.buttons[1][1].callback()
check("保留标记写入并刷新书籍详情", require("inkbridge_book_files").kept(managed_file)
    and shown[#shown].item_table[3].text == "文件存留 · 已标记保留")
check("标记保留时直接删除入口禁用", shown[#shown].item_table[4].enabled == false)
require("inkbridge_book_files").setKept(managed_file, false)
UI:close(shown[#shown])
local record_book = library_books[1]
local local_record = { file = managed_file, book_id = "local-id", record = {
    time = 500, source = "本机阅读", chapter = "真实第一章", excerpt = "第一章完整正文摘要", text = "本机同步锚点" } }
local cloud_record = { book_id = "local-id", record = {
    time = 600, source = "手机", chapter = "真实第二章", text = "来自手机的真实摘要" } }
record_book.local_records, record_book.cloud_records = { local_record }, { cloud_record }
Home.instance.book_overflow[1].callback()
detail = shown[#shown]
detail.item_table[7].callback()
local record_list = shown[#shown]
check("打开阅读记录先关闭书籍菜单避免遮挡", closed_widget == detail and record_list.modal)
check("统一列表包含本机和云端并按时间降序", #record_list.record_items == 2
    and record_list.record_items[1].chapter == "真实第二章" and record_list.record_items[2].chapter == "真实第一章")
check("记录卡片显示章节正文及来源范围", record_list.record_items[1].excerpt == "来自手机的真实摘要"
    and record_list.record_items[1].meta:find("云端记录", 1, true) ~= nil
    and record_list.record_items[2].excerpt == "第一章完整正文摘要")
record_list.record_items[2].callback(record_list)
local record_detail = shown[#shown]
check("记录详情保持模态并展示完整章节摘要锚点", closed_widget == record_list and record_detail.modal
    and record_detail.title == "真实第一章" and record_detail.text:find("本机同步锚点", 1, true) ~= nil)
opened = nil; record_detail.buttons_table[1][1].callback()
check("拒绝跳至其他版本的书库记录", opened == nil and Home.instance ~= nil)
UI:close(shown[#shown]); UI:show(record_detail)
local RecordLibrary = require("inkbridge_library")
local old_delete_local, old_delete_cloud = RecordLibrary.delete_local, RecordLibrary.delete_cloud
local removed_row, remove_count = nil, 0
RecordLibrary.delete_local = function(target) removed_row = target; remove_count = remove_count + 1; return true end
record_detail.buttons_table[1][2].callback()
local record_confirm = shown[#shown]
check("从记录详情删除仍需逐条确认", remove_count == 0 and record_confirm.ok_text == "删除此条")
UI:close(record_confirm)
check("取消记录删除不触碰数据", remove_count == 0 and #record_book.local_records == 1)
record_detail.buttons_table[1][2].callback()
shown[#shown].ok_callback()
record_list = shown[#shown - 1]
check("确认只删除原本机条目并刷新列表", removed_row == local_record and remove_count == 1
    and #record_book.local_records == 0 and #record_book.cloud_records == 1 and #record_list.record_items == 1)
record_list.record_items[1].callback(record_list)
record_detail = shown[#shown]
local cloud_target
RecordLibrary.delete_cloud = function(client, selected_book, target, done)
    check("确认删除时使用当前插件核对同步目标", client == plugin)
    cloud_target = target
    check("云端删除交付原书和原记录", selected_book == record_book and target == cloud_record)
    done(false, "云端版本已变化，未删除。")
end
record_detail.buttons_table[1][2].callback(); shown[#shown].ok_callback()
check("云端拒绝时保留记录", cloud_target == cloud_record and #record_book.cloud_records == 1
    and shown[#shown].text == "云端版本已变化，未删除。")
record_detail.close_callback()
check("原生关闭按钮也返回统一记录列表", shown[#shown].title == "阅读记录" and #shown[#shown].record_items == 1)
RecordLibrary.delete_local, RecordLibrary.delete_cloud = old_delete_local, old_delete_cloud
UI:close(shown[#shown]); UI:close(record_detail)
row = assert(findRow(Home.instance.content, "Book 01"), "完整文件名对应的可点击书库行")
do
    local stat, state = fs.symlinkattributes, require("inkbridge_state")
    local saved = state.book_id
    opened = nil
    for _,mode in ipairs({"link", "missing", "changed", "error"}) do
        fs.symlinkattributes = function()
            if mode=="missing" then return end
            return {mode = mode=="link" and "link" or "file"}
        end
        state.book_id = function() if mode=="error" then error("read") end; return string.rep("b",32) end
        row:onHomeRecord()
        check("过期书目不打开且留在书库："..mode, not opened and Home.instance and Home.instance.view=="library")
        UI:close(shown[#shown])
    end
    fs.symlinkattributes, state.book_id = stat, saved
end
row:onHomeRecord()
check("书库点击本地书名直接阅读", opened == "/books/book-1.epub" and Home.instance == nil)
buttons = {}; Home.show(plugin, "library", 1, data)
local webdav_tab = button("WebDAV"); buttons = {}; webdav_tab.callback()
check("WebDAV作为可选来源独立切换", Home.instance.library_data.source == "webdav"
    and not Home.instance.library_data.loading)
check("远端未配置时留在书库显示选择入口", findText(Home.instance[1], "请选择 WebDAV 书籍目录") ~= nil)
local local_tab = button("本地"); buttons = {}; local_tab.callback()
check("切回本地不要求WebDAV配置", Home.instance.library_data.source == "local")
Home.instance:onHomeBack()
check("书库物理返回回到正在阅读", Home.instance and Home.instance.view == "reading")
Home.instance:leave()
local Lib = require("inkbridge_library")
local old_root, old_scan = Lib.localRoot, Lib.scanLocal
local local_done, cancelled
Lib.localRoot = function() return "/books" end
do
    local dev, top, starts, stops, done, opts = require("device"), nil, 0, 0
    local old_eink, old_top = dev.hasEinkScreen, UI.getTopmostVisibleWidget
    dev.hasEinkScreen = function() return true end
    UI.getTopmostVisibleWidget = function() return top or Home.instance end
    Lib.scanLocal = function(_, cb, options)
        starts, done, opts = starts + 1, cb, options
        return function(notify)
            stops = stops + 1
            if notify then cb(false, "已停止扫描，结果不完整。", 0, {}, {{file="/books/a.txt",title="a.txt"}}) end
        end
    end
    local function start()
        buttons = {}; Home.show(plugin)
        local p = Home.instance
        p.tabs.library.callback(); p.tabs.library.callback()
        return p
    end
    local p = start()
    check("墨水屏首批未返回时连点只启动一次", starts == 1 and opts.is_current() and Home.instance == p)
    local count = #shown
    done(true, {{file="/books/a.txt", title="a.txt"}}, 0, {})
    check("短扫描直接显示成品且只开一个窗口", #shown == count + 1 and Home.instance.view == "library"
        and #Home.instance.library_rows == 1 and not Home.instance.library_data.loading and stops == 0)
    Home.instance:leave()
    p = start(); opts.progress{books=80,folders=1,skipped=0}
    local loading = Home.instance
    check("长扫描交接不重扫且首批进度节流", starts == 2 and stops == 0 and opts.is_current()
        and loading.library_data.loading and scheduled[loading.progress_tick] == 0.8)
    loading.breadcrumb[2].callback()
    check("交接后停止保留部分结果", stops == 1 and Home.instance.library_data.stopped
        and #Home.instance.library_rows == 1 and not loading.progress_tick)
    Home.instance:leave()
    p = start(); p:onSuspend(); p:onSuspend(); done(true, {}, 0, {})
    check("首批等待期间休眠只取消一次且不跳页", stops == 2 and Home.instance == p and not p.opening_library)
    p:leave(); p = start(); p:leave(); opts.progress{}; done(true, {}, 0, {})
    check("离开后不接受迟到进度和完成", stops == 3 and not Home.instance)
    p = start(); top = {}; opts.progress{}; top = nil
    check("弹窗挡住页面时取消进入", stops == 4 and Home.instance == p and not p.opening_library)
    p.tabs.library.callback(); done(false, "目录读取失败", 0)
    check("首批失败保留重试入口", Home.instance.library_data.error == "目录读取失败" and Home.instance.breadcrumb[2])
    Home.instance:leave()
    do
        local old_iter, stack = UI.topdown_widgets_iter
        UI.topdown_widgets_iter = function()
            local n = 0
            return function() n = n + 1; return stack[n] end
        end
        local notice = { inkbridge_upload_success = true, timeout = 4 }
        p = start(); top = notice; stack = { notice, p }
        done(true, {{file="/books/a.txt", title="a.txt"}}, 0, {})
        check("上传成功提示不吞掉首次进入短书库", Home.instance.view == "library" and #Home.instance.library_rows == 1)
        top = nil; Home.instance:leave()
        p = start(); top = notice; stack = { notice, notice, p }
        local before = starts
        opts.progress{books=80,folders=1,skipped=0}
        check("多条上传成功提示下仍交接原扫描", Home.instance.view == "library" and Home.instance.cancel_scan and opts.is_current())
        done(true, {}, 0, {})
        check("提示下长扫描只启动一次并完成", starts == before and Home.instance.view == "library" and not Home.instance.library_data.loading)
        top = nil; Home.instance:leave()
        p = start(); top = notice; stack = { notice, {modal=true}, p }
        done(true, {}, 0, {})
        check("成功提示下面还有确认框时不抢回书库", Home.instance == p and not p.opening_library)
        top = nil; Home.instance:leave()
        p = start(); top = { text = "墨桥：阅读进度上传成功。", timeout = 4 }; stack = {top,p}
        done(true, {}, 0, {})
        check("不能靠提示文案或时长放行其他弹窗", Home.instance == p and not p.opening_library)
        top = nil; Home.instance:leave()
        local preview = require("inkbridge_home_preview")
        local needed, begin, store, finish = preview.needed, preview.start, History.storePreviews
        preview.needed = function() return true end
        preview.start = function(_, cb) finish = cb end
        History.storePreviews = function() return true end
        p = start(); finish(true, {}, 1)
        check("预览先完成时仍保留切页任务", Home.instance == p and p.opening_library and opts.is_current())
        done(true, {}, 0, {})
        check("预览不重建首页打断书库切换", Home.instance.view == "library")
        Home.instance:leave()
        preview.needed, preview.start, History.storePreviews = needed, begin, store
        UI.topdown_widgets_iter = old_iter
    end
    local old_is_android, old_android = dev.isAndroid, package.loaded.android
    dev.hasEinkScreen = function() return false end
    dev.isAndroid = function() return true end
    for _, case in ipairs({
        {"汉王 P7 小写", {brand="hanvon",model="p7"}, true},
        {"汉王 P7 大写", {brand="HANVON",model="P7"}, true},
        {"其他品牌同型号", {brand="other",model="P7"}, false},
        {"汉王其他型号", {brand="hanvon",model="P70"}, false},
        {"无安卓属性", nil, false},
    }) do
        package.loaded.android = {prop=case[2]}
        local before = starts
        p = start()
        check(case[1] .. " 按设备选择首批扫描", starts == before + 1
            and (Home.instance == p) == case[3] and (not not p.opening_library) == case[3])
        done(true, {{file="/books/a.txt",title="a.txt"}}, 0, {})
        check(case[1] .. " 扫描完成仅有一个书库", Home.instance.view == "library"
            and #Home.instance.library_rows == 1 and not Home.instance.library_data.loading and starts == before + 1)
        Home.instance:leave()
    end
    dev.isAndroid, package.loaded.android = old_is_android, old_android
    dev.hasEinkScreen, UI.getTopmostVisibleWidget = old_eink, old_top
end
Lib.scanLocal = function(_, cb) local_done = cb; return function() cancelled = true end end
buttons = {}; Home.show(plugin, "library")
check("本地扫描期间仍显示完整书库导航", Home.instance.library_data.loading and Home.instance.source_button ~= nil)
Home.instance:leave()
local_done(true, {}, 0)
check("离开本地书库终止扫描且迟到结果不重开页面", cancelled and Home.instance == nil)
do
    local notify, progress, starts, stops = nil, nil, 0, 0
    Lib.scanLocal = function(_, cb, opts)
        starts, notify, progress = starts + 1, cb, opts.progress
        return function() stops = stops + 1 end
    end
    Home.show(plugin, "library")
    local p = Home.instance
    local value = { books = 1, folders = 0, skipped = 0 }
    progress(value)
    local tick = p.progress_tick
    p:onSuspend(); p:onSuspend(); progress(value); notify(true, {}, 0); tick()
    check("休眠只取消一次并隔离旧进度与完成回调", stops == 1 and Home.instance == p and not scheduled[tick]
        and not p.progress_tick and not p.cancel_scan and p.library_data.loading)
    p:onResume(); p:onResume()
    check("唤醒只启动一次新扫描", starts == 2 and Home.instance ~= p and Home.instance.cancel_scan)
    Home.instance:leave()
    check("离开不重复取消旧扫描", stops == 2)
end
do
    local opts, root, finish
    Lib.scanLocal = function(path, cb, options)
        root, finish, opts = path, cb, options
        return function(notify)
            if notify then cb(false, "已停止扫描，结果不完整。", 0, {}, {{file="/books/a.txt",title="a.txt"}}) end
        end
    end
    Home.show(plugin, "library")
    local first = Home.instance
    opts.progress{books=2, folders=1, skipped=0}
    local tick = first.progress_tick
    opts.progress{books=5, folders=2, skipped=1}
    check("首次本地扫描进度合并至0.8秒且只排一次", tick == first.progress_tick and scheduled[tick] == 0.8)
    scheduled[tick] = nil; tick()
    check("进度采用最新计数", first.library_status.text == "扫描 5 本 · 2 目录 · 跳过 1")
    opts.progress{books=6, folders=2, skipped=1}
    local next_tick = first.progress_tick
    check("长扫描后续进度仍按半秒更新", scheduled[next_tick] == 0.5)
    first.breadcrumb[2].callback()
    check("停止后撤销未显示的进度", not scheduled[next_tick])
    check("停止显示本地第五参数部分书目", Home.instance.library_data.stopped and #Home.instance.library_rows == 1)
    local late = finish
    Home.instance.breadcrumb[2].callback()
    late(true, {}, 0)
    check("重试隔离旧完成回调", Home.instance.library_data.loading and #Home.instance.library_rows == 1)
    finish(false, "无法读取", 0, {}, {{file="/books/b.txt",title="b.txt"}})
    check("失败不覆盖原列表", Home.instance.library_data.books[1].file == "/books/a.txt")
    Lib.localRoot = function() return "/new" end
    Home.instance.breadcrumb[2].callback()
    check("目录变化重新取根且清空旧列表", root == "/new" and #Home.instance.library_rows == 0)
    Home.instance:leave()
    local files = {}
    for i=1,40 do files[i]={file="/new/"..i..".txt",title=i..".txt"} end
    Home.show(plugin,"library",2,{source="local",root="/new",books=files,error="读取失败"})
    Home.instance.breadcrumb[2].callback()
    check("重试保留第二页", Home.instance.library_page==2 and Home.instance.library_data.books==files)
    finish(true,files,0,{})
    check("重扫成功仍在第二页", Home.instance.library_page==2 and not Home.instance.library_data.error)
    Home.instance:leave()
end
do
    local lfs = require("libs/libkoreader-lfs")
    local attrs, time, clock, stamp = lfs.attributes, os.time, 1000, 10
    local root, finish = "/preview"
    Lib.localRoot = function() return root end
    Lib.scanLocal = function(_, cb) finish = cb; return function() end end
    lfs.attributes = function(path, key)
        if path == root and not key then return { mode = "directory", modification = stamp } end
        return attrs(path, key)
    end
    os.time = function() return clock end
    local files = {}
    for i = 1, 40 do
        local title = string.format("Title%02d.txt", i)
        files[i] = { file = root .. "/" .. title, title = title }
    end
    local function load()
        Home.show(plugin, "library")
        finish(true, files, 0, {})
        Home.instance:leave()
    end
    load()
    Home.show(plugin, "library")
    local p = Home.instance
    check("重进同一书库先显示限量预览", p.library_preview and #p.library_preview <= math.min(24, p.library_capacity)
        and p.library_preview[1].title == "Title01.txt" and not p.library_preview[1].file)
    check("预览没有旧书操作和旧记录", #p.library_rows == 0 and not p.book_overflow and #p.library_data.books == 0
        and not findRow(p.content, "Title01"))
    finish(true, {{title="New.txt", file=root.."/New.txt"}}, 0, {})
    check("同时间戳换书后按实际扫描结果替换首屏", not Home.instance.library_preview
        and #Home.instance.library_rows == 1 and Home.instance.library_rows[1].title == "New.txt")
    Home.instance:leave()
    stamp = stamp + 1
    Home.show(plugin, "library")
    check("目录时间变化不显示旧预览", not Home.instance.library_preview)
    Home.instance:leave()
    load(); clock = clock + 61
    Home.show(plugin, "library")
    check("过期预览失效", not Home.instance.library_preview)
    Home.instance:leave()
    load(); clock = clock - 1
    Home.show(plugin, "library")
    check("系统时间倒退不使用预览", not Home.instance.library_preview)
    Home.instance:leave()
    local saved_options = values[Lib.VIEW_KEY]
    for key, changed in pairs({ sort = "descending", mode = "all", density = "large" }) do
        values[Lib.VIEW_KEY] = { sort = "name", mode = "folders", density = "normal" }
        load(); values[Lib.VIEW_KEY][key] = changed
        Home.show(plugin, "library")
        check("更改书库选项失效：" .. key, not Home.instance.library_preview)
        Home.instance:leave()
    end
    values[Lib.VIEW_KEY] = saved_options
    load(); Home.show(plugin, "library")
    Home.instance:leave(); Home.show(plugin, "library")
    check("离开正在核对的预览后不再沿用", not Home.instance.library_preview)
    Home.instance:leave()
    Home.show(plugin, "library"); finish(true, files, 1, {})
    Home.instance:leave(); Home.show(plugin, "library")
    check("有跳过项的扫描不缓存", not Home.instance.library_preview)
    Home.instance:leave()
    local old_title = files[1].title
    files[1].title = string.rep("0", 8193)
    load(); Home.show(plugin, "library")
    check("单行超过字节上限时不保留该标题", not Home.instance.library_preview)
    files[1].title = old_title
    Home.instance:leave()
    load(); root = "/other"
    Home.show(plugin, "library")
    check("切换根目录不显示旧预览", not Home.instance.library_preview)
    Home.instance:leave()
    lfs.attributes, os.time = attrs, time
end
Lib.localRoot, Lib.scanLocal = old_root, old_scan
do
    local old_view, old_server, old_scan_folder = values[Lib.VIEW_KEY], values[Lib.SERVER_KEY], Lib.scanFolder
    values[Lib.SERVER_KEY], values[Lib.VIEW_KEY] = {type="webdav",url="books"}, {mode="folders"}
    local scans, stops, late = 0, 0
    Lib.scanFolder = function(_, _, done, options)
        scans, late = scans + 1, done
        options.progress{books=1,folders=1,skipped=0}
        return function() stops = stops + 1 end
    end
    Home.show(plugin, "library", 1, {source="webdav", loading=true})
    local p = Home.instance
    p:onSuspend(); p:onResume(); late(true,{},0,{},{})
    check("休眠取消远端目录和进度，恢复不重扫", stops == 1 and scans == 1 and Home.instance == p
        and not p.cancel_scan and not p.progress_tick and not p.library_data.loading and p.scan_control.text == "重试")
    p.scan_control.callback()
    check("手动重试可重开远端扫描", scans == 2 and Home.instance ~= p)
    Home.instance:leave()
    values[Lib.VIEW_KEY], values[Lib.SERVER_KEY], Lib.scanFolder = old_view, old_server, old_scan_folder
end
do
    local download = require("inkbridge_library_download")
    local start, root, progress = download.start, download.root, package.loaded.inkbridge_download_progress
    local old_view, old_server = values[Lib.VIEW_KEY], values[Lib.SERVER_KEY]
    local server = {type="webdav",url="books",address="http://test.invalid"}
    values[Lib.SERVER_KEY], values[Lib.VIEW_KEY] = server, {mode="folders"}
    local books, calls, target = {}, 0, "/saved"
    for i=1,40 do
        local title = i..".txt"
        books[i]={title=title,remote={path="books/"..title,title=title,item={filesize=55}}}
    end
    download.root=function() return target end
    package.loaded.inkbridge_download_progress={show=function() return function() end,function() end end}
    download.start=function(_,book,_,done)
        calls=calls+1
        if calls==1 then done(false,"断网",nil,"retry"); return end
        book.file=target.."/"..book.title
        done(true,"已保存",book.file)
    end
    Home.show(plugin,"library",2,{source="webdav",book_server=server,root="books",scan_scope="books",books=books})
    Home.instance.book_download[1].callback()
    local confirm=shown[#shown]
    confirm.ok_callback(); confirm.ok_callback()
    local retry=shown[#shown]
    check("下载失败仅提示一次重试",calls==1 and retry.ok_text=="重试")
    target="/changed"
    retry.ok_callback()
    check("保存目录变化阻止重试",calls==1)
    Home.instance.book_download[1].callback(); shown[#shown].ok_callback()
    check("下载成功保留第二页",calls==2 and Home.instance.library_page==2 and Home.instance.library_rows[1].file)
    Home.instance:leave()
    download.start, download.root, package.loaded.inkbridge_download_progress = start, root, progress
    values[Lib.VIEW_KEY], values[Lib.SERVER_KEY] = old_view, old_server
end

buttons = {}; Home.show(plugin, "library", 1, data)
local normal_rows = #Home.instance.library_rows
button("排序").callback()
local adjust = shown[#shown]
check("列表调整提供密度和排序选项", #adjust.buttons[1] == 3 and #adjust.buttons[2] == 2)
buttons = {}; adjust.buttons[1][1].callback()
check("紧凑列表增加每页书目并保存选项", #Home.instance.library_rows > normal_rows
    and Lib.viewOptions().density == "compact")
button("排序").callback(); adjust = shown[#shown]
buttons = {}; adjust.buttons[2][2].callback()
check("名称降序即时改变书目顺序", Home.instance.library_rows[1] == library_books[25]
    and Lib.viewOptions().sort == "descending")
Home.instance:leave()
Lib.setViewOption("sort", "name"); Lib.setViewOption("density", "normal")
do
    local state, original = require("inkbridge_state"), require("inkbridge_state").book_id
    local old, server = values[Lib.SERVER_KEY], { type="webdav",url="books",address="http://test.invalid" }
    values[Lib.SERVER_KEY] = server
    local b = {file="/books/test.epub", title="test.epub", id=displayed_id, remote={path="books/test.epub",title="test.epub"}}
    Home.show(plugin,"library",1,{source="webdav",book_server=server,root="books",scan_scope="books",books={b}})
    local active = Home.instance
    active.book_overflow[1].callback()
    local menu, scans, scan = shown[#shown], 0, Lib.scan
    Lib.scan = function() scans=scans+1 end
    state.book_id=function() return string.rep("b",32) end
    for _,a in ipairs(menu.item_table) do if a.short_text=="读取云端" then a.callback() end end
    check("不把换入书的记录挂到原书", scans==0 and b.id==displayed_id)
    Lib.scan=scan
    opened=nil
    menu.item_table[3].callback()
    check("详情打开前拒绝替换书", not opened and Home.instance==active)
    state.book_id=original; values[Lib.SERVER_KEY]=old
    if Home.instance then Home.instance:leave() end
end
do
    Home.show(plugin, "library", 2, data)
    button("搜索").callback()
    shown[#shown].input = "Book 25"
    shown[#shown].buttons[1][2].callback()
    check("查找最后一页的书", Home.instance.library_rows[1] == library_books[25])
    button("清除").callback()
    check("清除搜索恢复第二页", Home.instance.library_page == 2)
    Home.instance:leave()
end
local folder_data = { source = "local", root = "/books", books = {
    { file = "/books/fiction/nested.epub", title = "Nested.epub", local_records = {}, cloud_records = {} },
}, folders = { { path = "/books/fiction" }, { path = "/books/empty" } } }
buttons = {}; Home.show(plugin, "library", 1, folder_data)
button("搜索").callback()
shown[#shown].input = "  NESTED  "
shown[#shown].buttons[1][2].callback()
check("跨层搜索且保留实际文件", Home.instance.library_rows[1] == folder_data.books[1] and button("清除"))
Home.instance.book_overflow[1].callback()
local actions = shown[#shown].item_table
actions[#actions].callback()
check("从搜索定位所在目录", folder_data.directory == "books/fiction" and not folder_data.query)
Home.instance:onHomeBack()
button("搜索").callback()
shown[#shown].input = "不存在的名字"
shown[#shown].buttons[1][2].callback()
check("没有匹配项保留清除入口", #Home.instance.library_rows == 0 and button("清除"))
Home.instance:onHomeBack()
check("返回清除搜索不退出书库", Home.instance.library_data == folder_data and not folder_data.query)
check("文件夹视图保留空目录和真实层级", #Home.instance.library_rows == 2
    and Home.instance.library_rows[1].is_folder and Home.instance.library_rows[1].title == "empty")
findRow(Home.instance.content, "fiction"):onHomeRecord()
check("点击文件夹只显示本层书籍和上级入口", Home.instance.library_data.directory == "books/fiction"
    and Home.instance.breadcrumb[1].callback and Home.instance.library_rows[1].file == "/books/fiction/nested.epub")
Home.instance:onHomeBack()
check("子目录物理返回先回到书库上级", Home.instance.view == "library"
    and Home.instance.library_data.directory == "books")
local all_button = button("全部书籍"); buttons = {}; all_button.callback()
check("全部书籍视图跨目录显示且保留切换", #Home.instance.library_rows == 1
    and Home.instance.library_rows[1].title == "Nested.epub" and Lib.viewOptions().mode == "all")
Home.instance:leave(); Lib.setViewOption("mode", "folders")

local chapter_target
local chapter_ui = { document = { file = "real.epub", isXPointerInDocument = function(_, xp) return xp == "valid-xp" end },
    toc = { getTocTitleByPage = function(_, xp) chapter_target = xp; return "第七百一十七节：巨阳的伟大" end } }
check("章节按实际记录锚点查询而非当前页", History.captureChapter(chapter_ui,
    { book_file = "real.epub", xpointer = "valid-xp" }) == "第七百一十七节：巨阳的伟大" and chapter_target == "valid-xp")
chapter_target = nil
check("无效锚点不调用目录也不猜章节", History.captureChapter(chapter_ui, { xpointer = "invalid" }) == nil
    and chapter_target == nil)
check("异书不借用当前书章节", History.captureChapter(chapter_ui,
    { book_file = "another.epub", xpointer = "valid-xp" }) == nil)
check("缺目录接口明确留空", History.captureChapter({ document = chapter_ui.document }, { xpointer = "valid-xp" }) == nil)
History.observe({ ui = chapter_ui }, { text_anchor = "章节内的真实选段", xpointer = "valid-xp" }, "墨桥", "real.epub", "id")
check("观察记录时保存真实章节", History.load().books[1].records[1].chapter == "第七百一十七节：巨阳的伟大")
History.observe({ ui = {} }, { text_anchor = "关书时保留的章节选段", home_chapter = "真实关闭前章节" },
    "墨桥", "real.epub", "id")
check("关书后保留采集时章节快照", History.load().books[1].records[1].chapter == "真实关闭前章节")
readhistory.hist = saved_hist
buttons = {}; Home.show(plugin)
check("四分首页展示记录章节与选段", findText(Home.instance.content, "真实关闭前章节") ~= nil
    and findText(Home.instance.content, "关书时保留的章节选段") ~= nil)
Home.instance:leave()
local originals = History.load().books[1].records
local preview_result = {}
for i in ipairs(originals) do preview_result[i] = { chapter = "原书实际章节", excerpt = "从原书补全的真实正文选段。", status = "verified" } end
check("只向原来存在的同一条缓存补充原书预览", History.storePreviews("real.epub", "id", originals, preview_result, "file-stamp"))
local enriched = History.load().books[1].records[1]
check("补全章节选段不改同步锚点和原记录对象", enriched.text == originals[1].text
    and enriched.excerpt == "从原书补全的真实正文选段。" and originals[1].excerpt == nil)
History.add("real.epub", { text_anchor = enriched.text }, enriched.source, os.time(), "id")
check("重复读取同一锚点保留已核对的选段缓存", History.load().books[1].records[1].preview_stamp == "file-stamp")
buttons = {}; Home.show(plugin)
check("首页使用原书选段而非同步短锚点", findText(Home.instance.content, "从原书补全的真实正文选段。") ~= nil)
Home.instance:leave()
local current_records = History.load().books[1].records
check("异书身份不能补入章节选段", not History.storePreviews("real.epub", "different-id", current_records, preview_result, "file-stamp"))
History.remove_record("real.epub", "id", current_records[1])
check("迟到的预览不会复活已删除记录", not History.storePreviews("real.epub", "id", { current_records[1] },
    { preview_result[1] }, "file-stamp"))

local Library = require("inkbridge_library")
local saved_view_options = values[Library.VIEW_KEY]
values[Library.VIEW_KEY] = nil
Home.setLayout("invalid", { "older", "older", "invalid" })
local normalized = Home.layoutOptions()
check("损坏布局配置补全且不重复模块", normalized.density == "normal"
    and table.concat(normalized.order, ",") == "older,clock,latest")
Home.setLayout("compact", { "latest", "clock", "older" })
buttons = {}; Home.show(plugin)
page = Home.instance
check("首页模块顺序真正应用到控件树", page.content[1] == page.home_regions[2]
    and page.content[2] == page.home_regions[1] and page.content[3] == page.home_regions[3])
check("紧凑模式保存间距且保留触控高度", page.layout_metrics.padding == 12
    and page.layout_metrics.navigation_height == 48 and page.tabs.reading.height >= 48)
button("设置").callback()
local settings_panel = shown[#shown]
settings_panel.buttons[1][1].callback()
check("首页设置提供布局入口", shown[#shown].title == "界面布局")
check("布局先选密度和恢复默认，再成对调整模块", shown[#shown].buttons[4][1].text == "恢复默认布局"
    and shown[#shown].buttons[6][1].text == "上移「较早记录」")
shown[#shown].buttons[6][1].callback()
check("上移操作重建页面且顺序持久化", Home.layoutOptions().order[2] == "older"
    and Home.instance.content[2] == Home.instance.home_regions[3])
button("设置").callback()
shown[#shown].buttons[1][1].callback()
shown[#shown].buttons[2][1].callback()
check("整体密度同步更新书库行密度", Home.layoutOptions().density == "normal"
    and Library.viewOptions().density == "normal")
Home.instance:leave()
values[Library.VIEW_KEY] = nil
local capacities = {}
for _, density in ipairs({ "compact", "normal", "large" }) do
    Home.setLayout(density, { "clock", "latest", "older" })
    Home.show(plugin, "reading")
    local ref = Home.instance
    ref:leave()
    Home.show(plugin, "history")
    check(density .. "历史底栏对齐阅读页", sameNavigation(Home.instance, ref))
    Home.instance:leave()
    buttons = {}; Home.show(plugin, "library", 999, data)
    page = Home.instance
    check(density .. "书库末页底栏对齐阅读页", sameNavigation(page, ref))
    capacities[density] = page.library_capacity
    check(density .. "书库页码显示与截断后的实际页一致", page.library_pager.text
        == page.library_page .. " / " .. page.library_pages
        and page.library_page == page.library_pages and page.history_page == page.library_page)
    check(density .. "书库末页无重复丢失", #page.library_rows
        == #library_books - (page.library_pages - 1) * page.library_capacity)
    check(density .. "书库行高不均摊剩余空白", page.library_row_height
        == (density == "compact" and 49 or density == "large" and 66 or 51))
    page:leave()
end
check("紧凑书库比宽松显示更多行", capacities.compact > capacities.large)
Home.setLayout("normal", { "clock", "latest", "older" })
values[Library.VIEW_KEY] = saved_view_options

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
