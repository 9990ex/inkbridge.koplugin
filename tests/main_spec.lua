-- ============================================================================
-- tests/main_spec.lua — InkBridge 主流程回归测试
--
-- 覆盖：文件名生成、位置比较、上传后清理暂存文件、未联网时的提示流程。
-- 运行： luajit tests/main_spec.lua   (在仓库根目录执行)
-- ============================================================================

dofile("tests/material_business_stub.lua")
local script_path = arg and arg[0] or "tests/main_spec.lua"
local script_dir  = script_path:match("^(.*)[/\\][^/\\]*$") or "."
local PLUGIN_DIR  = script_dir .. "/../inkbridge.koplugin"
package.path = PLUGIN_DIR .. "/?.lua;" .. package.path
local is_windows  = package.config:sub(1, 1) == "\\"
local null_device = is_windows and "nul" or "/dev/null"

-- ── 可观测的打桩设施 ───────────────────────────────────────────────────
local shown       = {}   -- UIManager:show 收到的内容
local wifi_prompt = nil  -- 未联网时 promptWifiOn 注册的回调
local connected   = true
local confirm_cb  = nil  -- ConfirmBox:new 收到的 ok_callback
local last_keyvalue = nil

package.preload["ui/widget/container/widgetcontainer"] = function()
    local Widget = {}
    Widget.__index = Widget
    function Widget:extend(proto)
        proto = proto or {}
        proto.__index = proto
        return setmetatable(proto, { __index = self })
    end
    return Widget
end
package.preload["ui/uimanager"] = function()
    return {
        show     = function(_, widget) shown[#shown + 1] = widget end,
        close    = function() end,
        nextTick = function(_, fn) fn() end,
    }
end
package.preload["ui/widget/infomessage"] = function() return { new = function(_, o) return o or {} end } end
package.preload["ui/widget/keyvaluepage"] = function()
    return { new = function(_, o) last_keyvalue = o; return o or {} end }
end
package.preload["ui/widget/inputdialog"] = function() return { new = function(_, o) return o or {} end } end
package.preload["ui/widget/buttondialog"] = function() return { new = function(_, o) return o or {} end } end
package.preload["ui/widget/confirmbox"]  = function()
    return { new = function(_, o) confirm_cb = o and o.ok_callback; return o or {} end }
end
package.preload["ui/event"] = function() return { new = function(_, n, a) return { name = n, arg = a } end } end
package.preload["rapidjson"] = function()
    return { encode = function() return "{}" end, decode = function() return nil, "stub" end }
end
package.preload["ui/network/manager"] = function()
    return {
        isConnected = function() return connected end,
        promptWifiOn = function(_, cb) wifi_prompt = cb end,
    }
end

local SETTINGS_DIR = (os.getenv("TEMP") or "/tmp")
    .. (is_windows and "\\" or "/") .. "ib-spec-settings"
package.preload["datastorage"] = function()
    return {
        getSettingsDir = function() return SETTINGS_DIR end,
        getDataDir = function() return SETTINGS_DIR .. (is_windows and "\\data" or "/data") end,
    }
end
package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function(path, mode)
        if mode ~= "file" then return nil end
        local file = io.open(path, "rb")
        if not file then return nil end
        file:close()
        return "file"
    end }
end
package.preload["util"] = function()
    return {
        tableDeepCopy = function(t)
            local c = {}
            for k, v in pairs(t or {}) do c[k] = v end
            return c
        end,
        makePath = function(dir)
            local path = is_windows and dir:gsub("/", "\\") or dir
            local command = is_windows and "mkdir" or "mkdir -p"
            os.execute(command .. ' "' .. path .. '" 2>' .. null_device)
            return true
        end,
    }
end

local InkBridge = dofile(PLUGIN_DIR .. "/main.lua")
local WebDAV    = require("inkbridge_webdav")
local State     = require("inkbridge_state")

-- ── 断言框架 ───────────────────────────────────────────────────────────
local passed, failed = 0, 0
local function check(label, cond, detail)
    if cond then
        passed = passed + 1
        print("    PASS  " .. label)
    else
        failed = failed + 1
        print(string.format("    FAIL  %s%s", label, detail and ("  -> " .. tostring(detail)) or ""))
    end
end
local function eq(label, got, want)
    check(label, got == want, string.format("得到 %s，期望 %s", tostring(got), tostring(want)))
end
local function contains(label, haystack, needle)
    check(label, type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil,
        string.format("[%s] 中找不到 [%s]", tostring(haystack), tostring(needle)))
end

local function row_value(rows, label)
    for _, row in ipairs(rows or {}) do
        if row[1] == label then return row[2] end
    end
end

local function item_index(items, text)
    for i, item in ipairs(items or {}) do
        if item.text == text then return i end
    end
end

local function new_plugin(overrides)
    local p = setmetatable({}, InkBridge)
    p.device_id    = "1700000000-8147"
    p.device_label = "汉王C7T"
    p.server       = { type = "webdav", address = "https://dav.example.com/dav", username = "u", password = "p", url = "/books" }
    for k, v in pairs(overrides or {}) do p[k] = v end
    return p
end

local function file_exists(path)
    local f = io.open(path, "r")
    if f then f:close(); return true end
    return false
end

local function resume_offline(plugin)
    local original = G_reader_settings
    G_reader_settings = { readSetting = function() return nil end }
    plugin:onResume()
    G_reader_settings = original
end

-- ============================================================================
print("== 1. _history_name（云端文件名生成）==")
-- ============================================================================
-- 目标格式：<书名>-MMDD-HHMMSS-<设备名>.<短哈希>.InkBridge.txt
do
    local plugin = new_plugin()
    local entry = {
        schema_version = 1,
        book_id = "deadbeefcafe1234deadbeefcafe1234",
        book_name = "示例书",
        percent = 0.47,
        updated_at = 1760000000,
    }
    local name = plugin:_history_name(entry)
    contains("以书名开头", name, "示例书-")
    contains("含短哈希（机器认书用，不能去掉）", name, ".deadbeef.InkBridge.txt")
    check("扩展名为 .txt", name:sub(-4) == ".txt")

    -- 时间部分：含月份、纯 ASCII、可排序。旧格式 %d%H日%M分%S秒 不含月份，
    -- 9 月 6 日与 10 月 6 日会生成同样的名字。
    local expect_ts = os.date("%m%d-%H%M%S", 1760000000)
    contains("时间格式为 MMDD-HHMMSS", name, "示例书-" .. expect_ts .. "-")
    check("时间部分不含汉字（日/分/秒）",
        name:find("日", 1, true) == nil and name:find("分", 1, true) == nil
        and name:find("秒", 1, true) == nil)
    eq("时间部分长度为 11", #expect_ts, 11)
    check("同秒上传独立命名", name ~= plugin:_history_name(entry))
    entry.book_name = "Story-1122-112233-Edition"
    local label, key = plugin:_record_device(plugin:_history_name(entry))
    eq("书名带时间不干扰设备名", label, plugin.device_label)
    local _, key2 = new_plugin{device_id="B"}:_record_device(new_plugin{device_id="B"}:_history_name(entry))
    check("同名设备来源独立", key and key2 and key ~= key2)
    eq("旧时间书名按最后一段解析", plugin:_record_device("Book-1122-112233-Edition-1229-120000-Phone-1.deadbeef.InkBridge.txt"), "Phone-1")
end

do
    -- 设备标识：只保留设备名，不再拼设备 ID 尾四位
    local plugin = new_plugin({ device_id = "1791209408-8147" })
    local name = plugin:_history_name({
        book_id = "deadbeefcafe1234", book_name = "书", updated_at = 1760000000,
    })
    contains("设备名后面直接跟短哈希（不含设备 ID 尾四位）", name, "-汉王C7T.deadbeef.InkBridge.txt")
    check("不拼接原始设备 ID", not name:find(plugin.device_id, 1, true), name)
end

do
    -- 非法字符必须被替换，避免生成设备上非法的文件名
    local plugin = new_plugin()
    local name = plugin:_history_name({
        book_id = "deadbeefcafe1234", book_name = 'a/b:c*?"<>|d',
        updated_at = 1760000000,
    })
    contains("非法字符替换为下划线", name, "a_b_c__")
    check("结果里没有路径分隔符等非法字符", name:find("[/:*?]", 1) == nil, name)
end

do
    -- 长度限制必须按字符算：按字节截断会把一个汉字劈成半个，产生非法 UTF-8
    local plugin = new_plugin({ device_label = string.rep("设", 40) })
    local long_name = string.rep("长", 100)
    local name = plugin:_history_name({
        book_id = "deadbeefcafe1234", book_name = long_name, updated_at = 1760000000,
    })
    local prefix = name:match("^(.-)%-%d%d%d%d%-%d%d%d%d%d%d%-") or ""
    check("书名截断后为临时文件留出字节余量", #name <= 250 and #prefix > 0 and State._utf8_len(prefix) <= 40 and #prefix % 3 == 0)
    local label = plugin:_record_device(name)
    eq("设备名截断到 DEVICE_LABEL_MAX 个字符", State._utf8_len(label or ""),
       InkBridge.DEVICE_LABEL_MAX)
end

do
    -- 书名缺失时用回退名，不能生成以 "-" 开头的文件名
    local plugin = new_plugin()
    local name = plugin:_history_name({
        book_id = "deadbeefcafe1234", book_name = "", updated_at = 1760000000,
    })
    contains("书名缺失时回退为 book", name, "book-")
    check("不以分隔符开头", name:sub(1, 1) ~= "-")
end

-- ============================================================================
print("== 2. _position_differs（位置比较）==")
-- ============================================================================
do
    local plugin = new_plugin()
    check("双方都有相同 xpointer -> 相同",
        plugin:_position_differs({ xpointer = "/body/p[1]" }, { xpointer = "/body/p[1]" }) == false)
    check("xpointer 不同 -> 不同",
        plugin:_position_differs({ xpointer = "/body/p[1]" }, { xpointer = "/body/p[2]" }) == true)
    check("无 xpointer 时按页码比较",
        plugin:_position_differs({ page = 10 }, { page = 11 }) == true)
    check("页码相同 -> 相同",
        plugin:_position_differs({ page = 10 }, { page = 10 }) == false)
    check("只剩百分比时按阈值比较",
        plugin:_position_differs({ percent = 0.40 }, { percent = 0.41 }) == true)
    check("百分比微差 -> 视为相同",
        plugin:_position_differs({ percent = 0.40000 }, { percent = 0.40001 }) == false)
end

-- ============================================================================
print("== 3. 上传后清理本地暂存文件 ==")
-- ============================================================================
do
    local plugin = new_plugin()
    local entry = {
        schema_version = 1,
        book_id = "deadbeefcafe1234deadbeefcafe1234",
        -- 用 ASCII 书名：LuaJIT 在 Windows 上按 ANSI 代码页打开文件，
        -- 中文文件名会写不出来（设备端无此限制）。
        book_name = "TestBook",
        percent = 0.47,
        updated_at = 1760000000,
    }

    local real_upload = WebDAV.upload
    local captured = {}
    WebDAV.upload = function(_, staged_path, cb)
        captured.path = staged_path
        captured.existed_during_upload = file_exists(staged_path)
        cb(true, nil)
    end

    plugin:_sync(entry, "upload")
    WebDAV.upload = real_upload

    check("上传时暂存文件确实存在", captured.existed_during_upload == true)
    contains("暂存路径在插件自己的 staging 目录下", captured.path, SETTINGS_DIR)
    check("上传完成后暂存文件已被删除", file_exists(captured.path) == false, captured.path)
end

-- ============================================================================
print("== 4. 未联网时的提示流程 ==")
-- ============================================================================
do
    local plugin = new_plugin()
    local ran = 0
    connected = true
    wifi_prompt = nil
    plugin:_with_network(function() ran = ran + 1 end)
    eq("已联网：直接执行", ran, 1)
    eq("已联网：不弹 WiFi 询问", wifi_prompt, nil)
end

do
    local plugin = new_plugin()
    local ran = 0
    connected = false
    wifi_prompt = nil
    shown = {}
    plugin:_with_network(function() ran = ran + 1 end)
    eq("未联网：先不执行", ran, 0)
    check("未联网：弹出了开启 WiFi 的询问", wifi_prompt ~= nil)
    -- 用户同意并连上
    connected = true
    if wifi_prompt then wifi_prompt() end
    eq("连上后执行动作", ran, 1)
end

do
    local plugin = new_plugin()
    local ran = 0
    connected = false
    wifi_prompt = nil
    shown = {}
    plugin:_with_network(function() ran = ran + 1 end)
    -- 用户拒绝 / 连接失败：仍处于未联网
    if wifi_prompt then wifi_prompt() end
    eq("未连上则中止动作", ran, 0)
    check("给出了可见提示（不再静默）", #shown > 0)
    if #shown > 0 then contains("提示文案正确", shown[#shown].text, "未连接网络") end
end

-- ============================================================================
print("== 5. 未打开书籍时的即时提示 ==")
-- ============================================================================
do
    local plugin = new_plugin()
    plugin.ui = {}          -- 没有 document
    connected = false
    wifi_prompt = nil
    shown = {}
    plugin:upload_current()
    check("给出提示", #shown > 0)
    eq("未联网也不该先弹 WiFi（书本检查优先）", wifi_prompt, nil)
end

-- ============================================================================
print("== 6. 轻量同步状态页 ==")
-- ============================================================================
do
    local plugin = new_plugin({
        server = {
            type = "webdav",
            address = "https://secret-user:secret-password@dav.example.com/dav",
            username = "secret-user",
            password = "secret-password",
            url = "/books",
        },
    })
    plugin._status_book_context = function()
        return { book_name = "测试书", percent = 0.47, page = 47, total_pages = 100 }
    end
    local rows = plugin:_sync_status_rows()
    check("状态页包含本机 IPv6 状态", row_value(rows, "本机 IPv6") ~= nil)
    eq("状态页显示脱敏后的 WebDAV 目标", row_value(rows, "云端目标"), "https://dav.example.com/dav")
    eq("状态页显示同步目录", row_value(rows, "墨桥目录"), "/books")
    eq("状态页显示当前书", row_value(rows, "当前书籍"), "测试书")
    eq("状态页显示本地进度", row_value(rows, "本地位置"), "47.00%（第 47 / 100 页）")
    check("状态页不泄露用户名", not table.concat({
        tostring(row_value(rows, "云端目标") or ""), tostring(row_value(rows, "墨桥目录") or ""),
    }, "\n"):find("secret-user", 1, true))
    check("状态页不泄露密码", not table.concat({
        tostring(row_value(rows, "云端目标") or ""), tostring(row_value(rows, "墨桥目录") or ""),
    }, "\n"):find("secret-password", 1, true))

    last_keyvalue = nil
    plugin:show_sync_status()
    eq("使用 KeyValuePage 展示状态", last_keyvalue and last_keyvalue.title, require("_meta").inkbridge_title .. " · 同步状态")
    eq("状态页传入相同数据", row_value(last_keyvalue and last_keyvalue.kv_pairs, "当前书籍"), "测试书")

    local menu_items = {}
    plugin:addToMainMenu(menu_items)
    eq("升级沿用原插件标识", InkBridge.name, "inkbridge")
    local meta = require("_meta")
    eq("首页使用当前插件版本", plugin.version, meta.version)
    eq("插件管理显示中英文全名", meta.fullname, "墨桥" .. meta.version .. "; inkbridge " .. meta.version)
    eq("顶层页签显示中文名和版本", menu_items.inkbridge.text, meta.inkbridge_title)
    local about = plugin:_about_menu()
    eq("检查更新显示当前版本", about[1].text, "检查更新 · v" .. meta.version)
    check("项目主页显示中英文全名", about[3].text:find(meta.fullname, 1, true))
    eq("墨桥页签使用汉字桥图标", menu_items.inkbridge.icon, "inkbridge-bridge")
    eq("菜单入口不再指定工具子菜单", menu_items.inkbridge.sorting_hint, nil)
    check("墨桥保留原位下拉菜单入口", menu_items.inkbridge.callback == nil
        and type(menu_items.inkbridge.sub_item_table_func) == "function")
    local menu = menu_items.inkbridge.sub_item_table_func()
    for i, label in ipairs({ "上传进度", "下载进度", "同步状态", "同步设置", "Web 后台", "关于墨桥" }) do
        eq("下拉图标顺序" .. i, menu[i].text, label)
        check("下拉动作带有图标" .. i, type(menu[i].icon) == "string")
    end
    check("同步设置动态生成", type(menu[4].sub_item_table_func) == "function")
    local bookmenu = menu_items.inkbridge_book.sub_item_table_func()
    check("墨页签使用独立汉字图标", menu_items.inkbridge_book.icon == "inkbridge-ink")
    for i, label in ipairs({ "章节目录", "搜索正文", "快速跳转", "阅读显示", "书籍重构", "首页" }) do
        eq("墨页签书籍操作顺序" .. i, bookmenu[i].text, label)
    end
    eq("桥与首页使用相同的更新项", menu[6].sub_item_table_func()[1].text, about[1].text)
    check("阅读器直接打开 Web 后台", menu[5].callback and not menu[5].sub_item_table_func)
    check("桥页签保留首次配置提示", #menu == 6 or #menu == 7 and menu[7]._inkbridge_setup)
    check("没有打开书时禁用章节搜索和跳转", not bookmenu[1].enabled_func()
        and not bookmenu[2].enabled_func() and not bookmenu[3].enabled_func())
    local chapter_calls, search_calls, goto_calls = 0, 0, 0
    plugin.ui = { document = {}, toc = { onShowToc = function() chapter_calls = chapter_calls + 1 end },
        search = { onShowFulltextSearchInput = function() search_calls = search_calls + 1 end },
        gotopage = { onShowGotoDialog = function() goto_calls = goto_calls + 1 end } }
    check("打开书后动态启用三个书籍入口", bookmenu[1].enabled_func()
        and bookmenu[2].enabled_func() and bookmenu[3].enabled_func())
    bookmenu[1].callback(); bookmenu[2].callback(); bookmenu[3].callback()
    check("书籍入口调用当前阅读器原生功能", chapter_calls == 1 and search_calls == 1 and goto_calls == 1)
    plugin.ui = nil
    local rebuild_plugin
    package.loaded["inkbridge_rebuild_ui"] = { show = function(p) rebuild_plugin = p end }
    bookmenu[5].callback()
    check("书籍重构按需加载并接收当前插件", rebuild_plugin == plugin)
    package.loaded["inkbridge_rebuild_ui"] = nil
    local menu_tabs = {
        { icon = "appbar.navigation" },
        { icon = "appbar.tools", menu_items.inkbridge },
    }
    menu_items.inkbridge.id = "inkbridge"
    local mock_menu = { tab_item_table = menu_tabs }
    check("菜单排序后提升为独立顶层页签", InkBridge._promote_menu_tab(mock_menu)
        and menu_tabs[1].icon == "inkbridge-bridge")
    check("提升后从工具页签列表移除", #menu_tabs[3] == 0)
    eq("提升保留桥字图标", menu_tabs[1].icon, "inkbridge-bridge")
    check("独立页签标记原位网格且不弹窗", menu_tabs[1]._inkbridge_grid
        and menu_tabs[1].callback == nil)
    check("重复刷新不会重复插入页签", not InkBridge._promote_menu_tab(mock_menu) and #menu_tabs == 3)
    local bridge = table.remove(menu_tabs, 1)
    table.insert(menu_tabs, bridge)
    check("缓存中的桥页签也能移到第一位", InkBridge._promote_menu_tab(mock_menu)
        and menu_tabs[1] == bridge and #menu_tabs == 3)
    check("其他页签的相对顺序不变", menu_tabs[2].icon == "appbar.navigation"
        and menu_tabs[3].icon == "appbar.tools")
    menu_items.inkbridge_book.id = "inkbridge_book"
    table.insert(menu_tabs[3], menu_items.inkbridge_book)
    check("墨提升为与桥平级的第二个页签", InkBridge._promote_menu_tab(mock_menu)
        and menu_tabs[1]._inkbridge_tab and menu_tabs[2]._inkbridge_book_tab
        and menu_tabs[2]._inkbridge_grid and menu_tabs[2].icon == "inkbridge-ink")
    check("两页签重复显示不重复创建", not InkBridge._promote_menu_tab(mock_menu) and #menu_tabs == 4)
    local menu_show_calls, rebuild_calls = 0, 0
    local show_menu = function() menu_show_calls = menu_show_calls + 1 end
    local cached_menu = {
        onShowMenu = show_menu,
        setUpdateItemTable = function(self)
            rebuild_calls = rebuild_calls + 1
            self.tab_item_table = menu_tabs
        end,
        tab_item_table = menu_tabs,
    }
    check("显示菜单前安装提升钩子", InkBridge._install_menu_promoter(cached_menu))
    cached_menu:onShowMenu()
    check("显示缓存菜单时执行钩子", menu_show_calls == 1 and rebuild_calls == 0)
    cached_menu.tab_item_table = nil
    cached_menu:onShowMenu()
    check("菜单首次构建后也执行提升", menu_show_calls == 2 and rebuild_calls == 1)
    check("菜单提升钩子只安装一次", not InkBridge._install_menu_promoter(cached_menu))
    local menu_class = { onShowMenu = show_menu }
    check("提升钩子可安装到KOReader菜单类", InkBridge._install_menu_promoter(menu_class))
    local new_menu_instance = setmetatable({ tab_item_table = menu_tabs }, { __index = menu_class })
    new_menu_instance:onShowMenu()
    check("后续创建的菜单实例继承提升钩子", menu_show_calls == 3)
    local icon_plugin = new_plugin{ path = PLUGIN_DIR }
    icon_plugin:_install_menu_icon()
    local icon_path = require("datastorage").getDataDir()
        .. (is_windows and "\\icons\\inkbridge-bridge.png" or "/icons/inkbridge-bridge.png")
    local icon_file = io.open(icon_path, "rb")
    local installed_icon = icon_file and icon_file:read("*a")
    if icon_file then icon_file:close() end
    check("首次启动安装桥字PNG菜单图标", installed_icon and installed_icon:sub(1, 8) == "\137PNG\r\n\26\n")
    icon_plugin:_install_menu_icon()
    local icon_check = io.open(icon_path, "rb")
    local icon_after_repeat = icon_check and icon_check:read("*a")
    if icon_check then icon_check:close() end
    eq("重复安装不覆盖已有图标", icon_after_repeat, installed_icon)
    local FileIO = require("inkbridge_fileio")
    local original_write = FileIO.write
    local stale = assert(io.open(icon_path, "wb")); stale:write("old icon"); stale:close()
    local writes = 0
    FileIO.write = function(path, data)
        writes = writes + 1
        check("图标更新委托共享完整写入模块", path:gsub("\\", "/"):sub(-20) == "inkbridge-bridge.png"
            and data == installed_icon)
        return false, "disk full"
    end
    check("图标更新失败不阻断启动", pcall(icon_plugin._install_menu_icon, icon_plugin))
    eq("图标内容改变时执行安全写入", writes, 1)
    local preserved = assert(io.open(icon_path, "rb"))
    eq("图标更新失败保留旧文件", preserved:read("*a"), "old icon")
    preserved:close()
    FileIO.write = original_write
    os.remove(icon_path)
end

-- ============================================================================
print("== 7. 下载临时文件路径 ==")
-- ============================================================================
-- ① 临时名必须是纯 ASCII：LuaJIT 在 Windows 上通过 ANSI 代码页打开文件，
-- 含中文的本地路径会直接报 “Illegal byte sequence”。
-- 设备端是 UTF-8 本来没事，但没有理由让一个临时文件名成为平台陷阱。
do
    local plugin = new_plugin()
    local path = plugin:_download_staging_path()

    local non_ascii = 0
    for i = 1, #path do
        if path:byte(i) > 127 then non_ascii = non_ascii + 1 end
    end
    eq("路径里没有非 ASCII 字节", non_ascii, 0)
    contains("位于插件自己的 staging 目录下", path, SETTINGS_DIR)
    check("以 .tmp 结尾", path:sub(-4) == ".tmp")

    -- 旧签名接受远端文件名；即使有人按老方式带参调用，也必须仍然是 ASCII
    local path2 = plugin:_download_staging_path("示例书-1006-130615-c7t.d31f852b.InkBridge.txt")
    check("带参调用也不含非 ASCII 且每次独占", path2 ~= path and not path2:find("[\128-\255]"))
end

-- ============================================================================
print("== 无墨桥历史时仍可手动读取 Moon+ ==")
do
    local MS = require("inkbridge_moonsync")
    local list, download, peek, import, confirm = WebDAV.list_history, WebDAV.download, MS.peek_po, MS.import_from_moon, WebDAV.confirm_jump
    local plugin = new_plugin()
    local entry = {book_id="txt-first-sync",book_name="测试TXT"}
    local imports, peeks, confirms = 0, 0, 0
    WebDAV.list_history = function(_,_,cb) cb(true,{}) end
    WebDAV.download = function(_,_,cb) cb(false,nil,"missing") end
    MS.peek_po = function(_,cb) peeks=peeks+1;cb({po={star=0,hash=100}}) end
    MS.import_from_moon = function() imports=imports+1 end
    WebDAV.confirm_jump = function() confirms=confirms+1 end
    plugin:_sync(entry,"download")
    eq("没有墨桥历史仍查Moon",peeks,1)
    eq("有Moon记录进入正文核对",imports,1)
    MS.peek_po = function(_,cb) peeks=peeks+1;cb(nil) end
    plugin:_sync(entry,"download")
    eq("两处均无记录不导入",imports,1)
    contains("两处无记录明确提示",shown[#shown].text,"没有找到")
    WebDAV.download = function(_,_,cb) cb(true,{book_id=entry.book_id}) end
    plugin:_sync(entry,"download")
    eq("旧版历史仍优先兼容",confirms,1)
    eq("旧版存在不额外查Moon",peeks,2)
    WebDAV.download = function(_,_,cb) cb(false,nil,"HTTP 403") end
    plugin:_sync(entry,"download")
    eq("旧版请求异常不吞错转Moon",peeks,2)
    contains("旧版请求异常如实提示",shown[#shown].text,"读取旧版远端记录失败")
    WebDAV.list_history, WebDAV.download, MS.peek_po, MS.import_from_moon, WebDAV.confirm_jump = list, download, peek, import, confirm
end

do
    local MS = require("inkbridge_moonsync")
    local list, download, choose, peek, confirm = WebDAV.list_history, WebDAV.download,
        WebDAV.choose_history, MS.peek_po, WebDAV.confirm_jump
    local plugin = new_plugin({ ui = {
        document = { file = "preview-book.epub", isXPointerInDocument = function() return true end },
        toc = { getTocTitleByPage = function() return "本机章节" end },
    } })
    local entry = { book_id = "preview-id", book_file = "preview-book.epub", book_name = "预览书",
        xpointer = "local-position", page = 12, total_pages = 100, percent = 0.12,
        text_anchor = "本机正文" }
    local opts_seen, expected_remote_time = nil, os.time() - 120
    local received_remote_time
    WebDAV.list_history = function(_, _, cb)
        cb(true, { { url = "/remote-record", modification = expected_remote_time } })
    end
    WebDAV.download = function(_, _, cb) cb(true, { book_id = entry.book_id,
        xpointer = "remote-position", page = 35, total_pages = 100, percent = 0.35,
        device_label = "Kindle", text_anchor = "远端正文" }) end
    WebDAV.choose_history = function(_, entries, cb) cb(entries[1]) end
    MS.peek_po = function(_, cb) cb(nil) end
    local old_position, reads = MS.local_position, 0
    MS.local_position = function() reads = reads + 1 end
    WebDAV.confirm_jump = function(_, remote, opts) opts_seen = opts; received_remote_time = remote.server_modified end
    plugin:_sync(entry, "download")
    MS.local_position = old_position
    eq("无静读天下记录不扫描正文", reads, 0)
    check("手动下载预览携带当前本机位置", opts_seen and opts_seen.local_entry == entry)
    eq("本机章节取自阅读器目录", entry.home_chapter, "本机章节")
    eq("远端列表服务器时间随预览传递", received_remote_time, expected_remote_time)
    check("预览提供回到本机上传的动作", opts_seen and type(opts_seen.on_upload) == "function")
    WebDAV.list_history, WebDAV.download, WebDAV.choose_history, MS.peek_po, WebDAV.confirm_jump =
        list, download, choose, peek, confirm
end

print("== 7. 自动清理默认关闭，模拟已验证目标测试保留策略 ==")
-- ============================================================================
-- 这是本项目里**唯一会删用户云端数据**的代码,每一条安全线都要有测试。
-- 删除不可逆 —— 出错的代价不是"多一个文件",而是"另一台设备的记录没了"。
do
    local original_list_history, original_download, original_delete =
        WebDAV.list_history, WebDAV.download, WebDAV.delete_file
    -- 真名格式:<书名>-MMDD-HHMMSS-<设备名>.<短哈希>.InkBridge.txt
    -- idx 让每条的 HMMSS 与 url 都唯一(否则 fixture 自己就会撞成一条)。
    local book_id = "deadbeefcafe1234deadbeefcafe1234"
    local collision_id = "deadbeef000000000000000000000000"
    local function record(device, time, idx)
        local name = "示例书-1006-" .. string.format("%06d", idx)
            .. "-" .. device .. ".deadbeef.InkBridge.txt"
        return { is_file = true, text = name, url = "/books/" .. name,
                 modification = time, etag = '"version-' .. tostring(idx) .. '"',
                 remote = { book_id = book_id, device_label = device,
                     device_id = device == "汉王C7T" and "1700000000-8147" or device } }
    end

    local function prune_plugin(items, delete_ok)
        local deleted, downloaded, payloads = {}, {}, {}
        for _, item in ipairs(items or {}) do payloads[item.url] = item end
        WebDAV.list_history = function(_, prefix, cb)
            eq("清理仍按短哈希列候选", prefix, "deadbeef")
            cb(items ~= nil, items)
        end
        WebDAV.download = function(_, url, cb)
            downloaded[#downloaded + 1] = url
            local item = payloads[url]
            cb(item ~= nil, item and item.remote, nil, item and item.etag)
        end
        WebDAV.delete_file = function(_, url, cb, etag)
            deleted[#deleted + 1] = { url = url, etag = etag }
            if delete_ok == "throw" then error("boom") end
            cb(delete_ok ~= false and type(etag) == "string" and etag:sub(1, 1) == '"')
        end
        local p = new_plugin()
        return p, deleted, downloaded
    end

    local function run_prune(p, keep_name)
        local got
        p:_prune_history(book_id, keep_name, function(n) got = n end)
        return got
    end

    local can_prune = WebDAV.can_auto_prune
    local unsafe = new_plugin()
    unsafe.server.can_auto_prune = true
    unsafe.server.etag = '"strong"'
    local listed = 0
    WebDAV.list_history = function() listed = listed + 1 end
    eq("未验证的目标不能靠配置标志或强格式 ETag 开启清理",run_prune(unsafe,"x"),0)
    eq("默认连清理目录请求也不发",listed,0)
    WebDAV.can_auto_prune = function() return true end
    -- ① 到上限为止:一条都不删
    local items = {}
    for i = 1, 3 do items[i] = record("汉王C7T", 1000 + i, i) end
    local p, del = prune_plugin(items)
    eq("恰好 3 条:不删", run_prune(p, "没有这条"), 0)
    eq("  也没发出删除请求", #del, 0)

    -- ② 超一条:删最旧的那一条
    items = {}
    for i = 1, 4 do items[i] = record("汉王C7T", 1000 + i, i) end
    p, del = prune_plugin(items)
    eq("4 条:删 1 条", run_prune(p, "没有这条"), 1)
    eq("  最旧的那条被删", del[1] and del[1].url, record("汉王C7T", 1001, 1).url)
    eq("  删除携带已核对的强ETag", del[1] and del[1].etag, '"version-1"')

    items = {}
    for i = 1, 3 do items[i] = record("汉王C7T", 1000 + i, i) end
    local collision = record("汉王C7T", 1, 99)
    collision.remote.book_id = collision_id
    items[4] = collision
    p, del = prune_plugin(items)
    eq("完整ID不同的短哈希碰撞项不触发清理", run_prune(p, "没有这条"), 0)
    eq("短哈希碰撞文件不删除", #del, 0)

    -- ③ 每台设备**各算各的** —— 这是"每设备 3 条"的关键
    items = {}
    for i = 1, 4 do items[i] = record("汉王C7T", 2000 + i, i) end          -- 4 条
    for i = 1, 3  do items[#items + 1] = record("Kindle", 3000 + i, 100 + i) end  -- 3 条
    p, del = prune_plugin(items)
    eq("两台设备:只删超限的那台", run_prune(p, "没有这条"), 1)
    eq("  删的是汉王最旧那条", del[1] and del[1].url, record("汉王C7T", 2001, 1).url)
    check("  没碰 Kindle 的任何一条",
          del[1].url ~= record("Kindle", 3001, 101).url
          and del[1].url ~= record("Kindle", 3002, 102).url)

    -- ④ ★ 刚上传的那一条**永不删**,哪怕服务器把它的时间戳给成 0(排到最后)
    items = {}
    for i = 1, 5 do items[i] = record("汉王C7T", 1000 + i, i) end
    local keep_name = record("汉王C7T", 1001, 1).text      -- 最旧的那条,就是"刚传的"
    p, del = prune_plugin(items)
    eq("刚上传的那条占一个名额", run_prune(p, keep_name), 2)
    check("  被删的不是它", del[1].url ~= record("汉王C7T", 1001, 1).url, del[1].url)
    check("  第二旧的被删", del[1].url == record("汉王C7T", 1002, 2).url
        or del[2].url == record("汉王C7T", 1002, 2).url)

    -- ⑤ 认不出设备名的记录(旧格式)一律不碰
    items = {}
    for i = 1, 4 do items[i] = record("汉王C7T", 1000 + i, i) end
    items[#items + 1] = { is_file = true, text = "InkBridge-deadbeef-1700000000.json",
                          url = "/books/InkBridge-deadbeef-1700000000.json",
                          modification = 1 }
    p, del = prune_plugin(items)
    eq("旧格式记录不参与计数", run_prune(p, "没有这条"), 1)
    eq("  只删了一条", #del, 1)
    check("  旧格式那条没被删",
          del[1].url ~= "/books/InkBridge-deadbeef-1700000000.json", del[1].url)

    items = {}
    for i = 1, 3 do items[i] = record("汉王C7T", 1000 + i, i) end
    items[4] = record("汉王C7T", 1, 4)
    items[4].etag = 'W/"weak"'
    items[5] = record("汉王C7T", 0, 5)
    items[6] = record("汉王C7T", -1, 6)
    p, del = prune_plugin(items)
    eq("弱ETag导致整轮自动清理中止", run_prune(p, "没有这条"), 0)
    eq("强ETag候选也不在预检不完整时删除", #del, 0)

    items = {}
    for i = 1, 5 do items[i] = record("汉王C7T", 1000 + i, i) end
    items[6] = record("汉王C7T", 0, 6)
    items[6].remote = nil
    p, del = prune_plugin(items)
    eq("未能读取候选记录时整轮自动清理中止", run_prune(p, "没有这条"), 0)
    eq("未完成身份预检时不发删除请求", #del, 0)

    -- ⑥ 列目录失败:什么都不删(保留总比删错好)
    p, del = prune_plugin(nil)
    eq("列目录失败:不删", run_prune(p, "没有这条"), 0)
    eq("  一条都没发出去", #del, 0)

    -- ⑦ 服务器拒绝删除:计数不涨,也不抛
    items = {}
    for i = 1, 4 do items[i] = record("汉王C7T", 1000 + i, i) end
    p, del = prune_plugin(items, false)
    eq("服务器拒绝:计数为 0", run_prune(p, "没有这条"), 0)
    eq("  但确实尝试过", #del, 1)

    -- ⑧ 删除抛异常:吃掉,继续删剩下的(不能让第 1 条失败挡住第 2 条)
    items = {}
    for i = 1, 5 do items[i] = record("汉王C7T", 1000 + i, i) end
    p, del = prune_plugin(items, "throw")
    eq("抛异常不传播,计数为 0", run_prune(p, "没有这条"), 0)
    eq("  并且把该试的两条都试了", #del, 2)

    -- ⑨ 没有条件删除接口时跳过,不退回无条件删除
    items = {}
    for i = 1, 5 do items[i] = record("汉王C7T", 1000 + i, i) end
    local p9 = new_plugin()
    local safe_delete = WebDAV.delete_file
    WebDAV.delete_file = nil
    eq("没有条件删除能力时跳过清理", run_prune(p9, "没有这条"), 0)
    WebDAV.delete_file = safe_delete

    -- ⑩ 三台设备各超限:条数相加
    items = {}
    for i = 1, 6 do items[i] = record("A", 1000 + i, i) end
    for i = 1, 5 do items[#items + 1] = record("B", 2000 + i, 100 + i) end
    for i = 1, 3 do items[#items + 1] = record("C", 3000 + i, 200 + i) end
    p, del = prune_plugin(items)
    p.device_id = "A"
    eq("只整理自己的历史，不替 B 清理", run_prune(p, "没有这条"), 3)
    eq("只发 A 的三个请求", #del, 3)
    items = {}
    for i=1,4 do items[i]=record("汉王C7T", i, i) end
    items[1].remote.device_id = "B"
    p,del = prune_plugin(items)
    eq("同名 A3+B1 不删除 B 唯一记录",run_prune(p,items[4].text),0)
    items[5]=record("汉王C7T",5,5)
    items[6]=record("汉王C7T",0,6); items[6].remote.device_id=nil
    p,del = prune_plugin(items)
    eq("同名 A4+B1 和缺失 ID 只删一条",run_prune(p,items[5].text),1)
    eq("只删 A 最旧记录",del[1] and del[1].url,items[2].url)
    items[6].remote.device_id = p.device_id
    items[6].url = "/outside/" .. items[6].text
    items[7]=items[3]
    p,del=prune_plugin(items)
    eq("重复条目和目录外路径不能挤占名额",run_prune(p,items[5].text),1)
    eq("只删预期路径",del[1] and del[1].url,items[2].url)

    -- ⑪ list_history 自己崩掉:整段被 pcall 包住,清理绝不能把上传流程带崩;
    --    但也必须**回调出去**,否则调用方会一直等。
    local p11 = new_plugin()
    WebDAV.list_history = function() error("dispatcher down") end
    local called = false
    local ok11 = pcall(function()
        p11:_prune_history(book_id, "x", function() called = true end)
    end)
    check("派发崩掉也不抛异常", ok11)
    eq("  仍然回调(计数 0)", called, true)

    -- ⑫ 清理过程中目标配置原地改变：在途请求保留原目标，停止后续删除且只回调一次。
    items = {}
    for i = 1, 5 do items[i] = record("汉王C7T", 1000 + i, i) end
    local p12, deleted12 = prune_plugin(items)
    local ui_manager = require("ui/uimanager")
    local original_next_tick, original_delete_file = ui_manager.nextTick, WebDAV.delete_file
    local pending_delete, delete_target, queue = nil, nil, {}
    ui_manager.nextTick = function(_, fn) queue[#queue + 1] = fn end
    WebDAV.delete_file = function(client, url, cb, etag)
        deleted12[#deleted12 + 1] = { url = url, etag = etag }
        delete_target = client.server.address
        pending_delete = cb
    end
    local callback_count, callback_n = 0, nil
    p12:_prune_history(book_id, "没有这条", function(n)
        callback_count = callback_count + 1
        callback_n = n
    end)
    local steps = 0
    while #queue > 0 and not pending_delete do
        steps = steps + 1; assert(steps < 30, "清理验证必须有界")
        table.remove(queue, 1)()
    end
    check("清理已发出首个条件删除", pending_delete ~= nil)
    p12.server.address = "https://changed.invalid"
    pending_delete(true)
    while #queue > 0 do table.remove(queue, 1)() end
    pending_delete(true)
    eq("在途清理使用开始时的服务器地址", delete_target, "https://dav.example.com/dav")
    eq("目标变化后不再继续删除", #deleted12, 1)
    eq("目标变化时只完成回调一次", callback_count, 1)
    eq("目标变化后报告已完成删除数", callback_n, 1)
    ui_manager.nextTick, WebDAV.delete_file = original_next_tick, original_delete_file

    WebDAV.can_auto_prune = can_prune
    WebDAV.list_history, WebDAV.download, WebDAV.delete_file =
        original_list_history, original_download, original_delete
end

-- ============================================================================
print("== 8. 设备名默认值（读设备型号）==")
-- ============================================================================
-- 设备名写进云端记录的文件名,而记录靠**设备名**区分来源 ——
-- 默认值全都一样的话,几台设备的记录会被当成同一台。
-- 探测有四个分支(安卓 / 通用 model / info() / 都没有),真机上只能碰运气遇到。
do
    local function with_device(dev, android)
        package.preload["device"]  = dev     and function() return dev end     or nil
        package.preload["android"] = android and function() return android end or nil
        package.loaded["device"]   = nil
        package.loaded["android"]  = nil
        return InkBridge._detect_device_model()
    end

    eq("Kindle:直接用 Device.model", with_device({ model = "KindlePaperWhite6" }), "KindlePaperWhite6")
    eq("Scribe 也是", with_device({ model = "KindleScribe" }), "KindleScribe")
    eq("Kobo 的型号带前缀", with_device({ model = "Kobo_luna" }), "Kobo_luna")

    -- 安卓:优先 android.prop.model(手机"设置→关于"里那个),它比 KOReader 用的
    -- android.prop.product(ro.product.name,常常只是代号)更好认
    eq("安卓:优先营销型号",
       with_device({ model = "PJZ110" }, { prop = { model = "OnePlus 13", product = "PJZ110" } }),
       "OnePlus 13")
    eq("安卓:没有 prop.model 时退回 Device.model",
       with_device({ model = "PJZ110" }, { prop = { product = "PJZ110" } }), "PJZ110")
    eq("安卓:prop 不是表也不炸",
       with_device({ model = "android-arm64" }, { prop = "坏数据" }), "android-arm64")

    -- 有些平台只给 :info()
    eq("没有 model 字段时试 info()",
       with_device({ info = function() return "PB1040" end }), "PB1040")
    eq("info() 抛异常时不留半个名字",
       with_device({ info = function() error("boom") end }), nil)

    -- 都拿不到:返回 nil,由调用方决定退回什么
    eq("没有 device 模块", with_device(nil), nil)
    eq("model 是 nil", with_device({}), nil)
    eq("model 是空串", with_device({ model = "" }), nil)
    eq("model 不是字符串", with_device({ model = 123 }), nil)

    package.preload["device"], package.preload["android"] = nil, nil
    package.loaded["device"], package.loaded["android"] = nil, nil
end

-- ============================================================================
print("== 9. 设备名长度上限（不能把两台设备截成同一个）==")
-- ============================================================================
do
    local function name_for(label)
        local p = new_plugin({ device_label = label })
        return p:_history_name({ book_id = "deadbeefcafe1234", book_name = "书",
                                 updated_at = 1760000000 })
    end

    -- ★ 这两台都是真实机型。上限若是 16,截断后都会变成 "KindlePaperWhit",
    -- 云端就会把它们当成**同一台设备** —— 选更新只挑一条、保留策略共用一个桶。
    local a = name_for("KindlePaperWhite5SE")
    local b = name_for("KindlePaperWhite6")
    contains("长型号完整保留", a, "-KindlePaperWhite5SE.deadbeef.InkBridge.txt")
    check("两种机型不会被截成同一个名字", a ~= b, a .. " vs " .. b)
    eq("上限是 32", InkBridge.DEVICE_LABEL_MAX, 32)

    -- 截断仍然按**字符**算:汉字不能被劈成半个
    local utf8_len = State._utf8_len
    local long = name_for(string.rep("长", 100))
    local label = new_plugin():_record_device(long)
    eq("超长名字按字符截到 32", utf8_len(label or ""), 32)

    -- 设备名里的非法字符照样要清掉(安卓型号可能带空格/斜杠)
    local weird = name_for("OnePlus 13/LE2110")
    check("非法字符被替换", weird:find("/", 1, true) == nil, weird)
    contains("空格保留(文件名允许)", weird, "OnePlus 13_LE2110")
end

do
    local History = require("inkbridge_home_history")
    local old_observe, old_write, old_upload = History.observe, State.write_file, WebDAV.upload
    local Moonsync = require("inkbridge_moonsync")
    local old_auto = Moonsync.auto_push
    local old_time = os.time
    os.time = function() return 1000 end
    local cached, source, cached_file, cached_id, moon_pushes = 0, nil, nil, nil, 0
    History.observe = function(_, entry, from, file, book_id)
        cached = cached + 1
        source, cached_file, cached_id = from, file, book_id
    end
    State.write_file = function() return true end
    local moon_entry
    Moonsync.auto_push = function(_, snapshot) moon_pushes = moon_pushes + 1; moon_entry = snapshot end
    local plugin = new_plugin{
        _staging_dir = function() return SETTINGS_DIR end,
        _prune_history = function(_, _, _, cb) if cb then cb(0) end end,
    }
    local entry = { book_id = "deadbeef", book_name = "书", book_file = "book.epub",
        text_anchor = "真实同步正文" }
    WebDAV.upload = function(_, _, cb) cb(false, "upload failed") end
    plugin:_sync(entry, "upload")
    eq("上传失败不产生首页记录", cached, 0)
    check("上传失败不标记为可越过的成功提示", not shown[#shown].inkbridge_upload_success)
    check("零秒上传失败省略耗时", not shown[#shown].text:find("用时", 1, true))
    WebDAV.upload = function(_, _, cb) cb(true) end
    plugin:_sync(entry, "upload")
    eq("成功上传才采集首页正文", cached, 1)
    check("零秒上传成功省略耗时", not shown[#shown].text:find("用时", 1, true))
    eq("上传来源不冒充静读天下", source, "墨桥 · 本机上传")
    eq("上传回调传递原书文件快照", cached_file, "book.epub")
    eq("上传回调传递原书身份快照", cached_id, "deadbeef")
    eq("手动上传仍写回 Moon+", moon_pushes, 1)
    eq("静读天下复核同一次上传的位置快照", moon_entry, entry)
    cached = 0
    plugin:_sync(entry, "upload", { close_document = true })
    eq("关书自动上传不触发 Moon+ 写回", cached, 1)
    eq("关书自动上传不触发 Moon+ 写回", moon_pushes, 1)
    check("关书零秒上传省略耗时", not shown[#shown].text:find("用时", 1, true))
    check("关书上传成功提示携带书库可识别的标记", shown[#shown].inkbridge_upload_success and shown[#shown].timeout == 4)
    do
        local ui = require("ui/uimanager")
        local old_home, old_top, old_auto_enabled = package.loaded.inkbridge_home, ui.getTopmostVisibleWidget, Moonsync.auto_enabled
        local page = {}
        package.loaded.inkbridge_home = {instance=page}
        ui.getTopmostVisibleWidget = function() return page end
        Moonsync.auto_enabled = function() return false end
        plugin.ui, plugin._close_upload_started = {document={}}, true
        plugin:_sync(entry, "upload")
        check("首页在顶时成功通知不拦截触控且关闭写回不误报跳过", shown[#shown].toast
            and shown[#shown].inkbridge_upload_success and not shown[#shown].text:find("静读天下"))
        ui.getTopmostVisibleWidget = function() return {modal=true} end
        plugin:_sync(entry, "upload", {close_document=true})
        check("确认框上方的通知不透传触控", not shown[#shown].toast)
        plugin.ui, plugin._close_upload_started = nil, nil
        package.loaded.inkbridge_home, ui.getTopmostVisibleWidget, Moonsync.auto_enabled = old_home, old_top, old_auto_enabled
    end
    WebDAV.upload = function(_, _, cb)
        os.time = function() return 1002 end
        cb(true)
    end
    plugin:_sync(entry, "upload", { close_document = true })
    contains("非零上传耗时仍显示", shown[#shown].text, "用时 2 秒")
    os.time = old_time
    WebDAV.upload = function(_, _, cb) cb(true) end

    local close_pruned = 0
    local close_plugin = new_plugin{
        _staging_dir = function() return SETTINGS_DIR end,
        _prune_history = function() close_pruned = close_pruned + 1 end,
    }
    local ui, deferred, old_connected = require("ui/uimanager"), nil,connected
    connected=true
    ui.scheduleIn=function(_,delay,fn) if delay>0 then deferred=fn end end
    close_plugin:_sync(entry, "upload", { close_document = true })
    check("未验证的目标关书后不安排清理",not deferred and close_pruned==0)
    local can_prune=WebDAV.can_auto_prune
    WebDAV.can_auto_prune=function() return true end
    close_plugin:_sync(entry, "upload", { close_document = true })
    eq("已验证目标关书不在当前回调清理", close_pruned, 0)
    assert(deferred)()
    eq("关书后延时整理一次",close_pruned,1)
    close_plugin:_sync(entry, "upload", { close_document = true })
    close_plugin:onSuspend(); deferred()
    eq("休眠后不启动迟到清理",close_pruned,1)
    local before = #shown
    close_plugin:_sync(entry, "upload")
    eq("休眠中不重启上传", #shown, before)
    resume_offline(close_plugin)
    WebDAV.can_auto_prune=can_prune
    ui.scheduleIn,connected,close_pruned=nil,old_connected,0
    local old_prepare, resume = Moonsync.prepare_document
    Moonsync.prepare_document = function(_, done) resume = done end
    close_plugin:_sync(entry, "upload")
    check("手动上传后等待正文统计", resume and moon_pushes == 1 and close_pruned == 0)
    resume("已取消"); resume()
    check("取消和重复完成回调不会触发写回或历史清理", moon_pushes == 1 and close_pruned == 0)
    contains("取消静读天下统计不抹掉墨桥上传结果",shown[#shown].text,"上传成功")
    Moonsync.prepare_document = old_prepare

    local pruned = 0
    local changing = new_plugin{
        _staging_dir = function() return SETTINGS_DIR end,
        _prune_history = function() pruned = pruned + 1 end,
    }
    WebDAV.upload = function(client, _, cb)
        client._inkbridge_original_plugin.server.address = "https://other.invalid/dav"
        cb(true)
    end
    local before_moon = moon_pushes
    changing:_sync(entry, "upload")
    eq("上传中目标变化时不清理另一服务器", pruned, 0)
    eq("上传中目标变化时不向另一服务器写Moon+", moon_pushes, before_moon)
    History.observe, State.write_file, WebDAV.upload, Moonsync.auto_push = old_observe, old_write, old_upload, old_auto
end

do
    local ui = require("ui/uimanager")
    local tick, write, upload = ui.nextTick, State.write_file, WebDAV.upload
    local queue, sent, writes, pruned = {}, {}, 0, 0
    ui.nextTick = function(_, fn) queue[#queue+1] = fn end
    State.write_file = function() writes=writes+1;return true end
    WebDAV.upload = function(_, _, cb) sent[#sent+1]=cb end
    local p = new_plugin{ _staging_dir=function() return SETTINGS_DIR end,
        _prune_history=function() pruned=pruned+1 end }
    local function push(page,close,id)
        p:_sync({book_id=id or "deadbeef",book_file="a.txt",page=page,updated_at=writes+1000},
            "upload",{close_document=close})
    end
    local function dispatch() table.remove(queue,1)() end
    local start=#shown
    for i=1,5 do push(1) end
    check("同位置五次上传只暂存、调度和提示一次",writes==1 and #queue==1 and #shown==start+1)
    dispatch();push(1,true);push(2,true);push(1,false,"deadbeef0002")
    check("关书同位置合并，翻页和另一本书各自上传",#queue==2 and writes==3)
    push(3)
    check("在途上限在暂存之前生效",#queue==2 and writes==3 and shown[#shown].text:find("未发出"))
    dispatch();dispatch()
    sent[1](false,"上传结果未确认，请先核对云端记录。","unconfirmed")
    eq("结果不明不误报失败",shown[#shown].text,"墨桥：上传结果未确认，请先核对云端记录。")
    push(1);dispatch();sent[1](false,"late");push(1)
    check("失败后能重试，旧回调不释放新请求",#sent==4 and #queue==0)
    sent[2](false,"上传请求未发出：后台任务繁忙。","not_started")
    eq("本地拒绝提示未发出",shown[#shown].text,"墨桥：上传请求未发出：后台任务繁忙。")
    sent[3](false,"fail");sent[4](false,"fail")
    push(1);p.server.url="/other";push(1);dispatch();dispatch()
    eq("原地切换目标不合并或发送旧请求",#sent,5)
    sent[5](false,"fail")
    WebDAV.upload=function()error("startup error")end
    push(1);dispatch();check("派发异常释放在途标记",not next(p._pending_uploads))
    WebDAV.upload=function(_,_,cb) cb(true) end
    push(1,true);dispatch();check("成功后释放在途标记且不整理",not next(p._pending_uploads) and pruned==0)
    local unschedule, removed, requests = ui.unschedule, 0, 0
    ui.unschedule = function(_, fn) if queue[1] == fn then removed = removed + 1 end end
    WebDAV.upload = function() requests = requests + 1 end
    push(3, true)
    local n = #shown
    p:onSuspend(); resume_offline(p); dispatch()
    check("休眠撤销待派发上传，恢复后旧回调不重启不弹窗", removed == 1 and not next(p._pending_uploads)
        and requests == 0 and #shown == n)
    ui.unschedule = unschedule
    ui.nextTick,State.write_file,WebDAV.upload=tick,write,upload
end

do
    local uploads, options = 0
    connected = true
    local plugin = new_plugin{
        _book_context = function() return { book_id = "deadbeef", percent = 0.5 } end,
        _sync = function(_, _, mode, opts)
            if mode == "upload" then uploads = uploads + 1; options = opts end
        end,
    }
    plugin:onCloseDocument()
    plugin:onCloseDocument()
    eq("关书事件每份文档只触发一次上传", uploads, 1)
    check("关书上传标记模式且不调用Moon+", options and options.close_document == true)

    connected = false
    local offline = new_plugin{
        _book_context = function() return { book_id = "deadbeef" } end,
        _sync = function() uploads = uploads + 1 end,
    }
    offline:onCloseDocument()
    eq("离线关书不派发上传", uploads, 1, shown[#shown].text)
    contains("离线关书明确提示未上传", shown[#shown].text, "未上传云端")
    connected = true
end

do
    local util = require("util")
    local old, disk = string.rep("a", 32), string.rep("b", 32)
    local calls, reads = {}, 0
    util.partialMD5 = function() reads = reads + 1; return disk end
    local plugin = new_plugin{
        ui = { document = { file = "same.txt" }, doc_settings = { readSetting = function() return old end } },
        auto_check_enabled = function() return false end,
        _sync = function(_, entry, mode) calls[#calls + 1] = { mode = mode, id = entry.book_id } end,
    }
    plugin:onReaderReady()
    connected = false
    plugin:_auto_check_remote()
    eq("离线自动检查不重复读书", reads, 1)
    connected = true
    plugin:upload_current()
    eq("同名新版手动上传使用当前文件标识", calls[1] and calls[1].id, disk)
    plugin:download_current()
    eq("同名新版只查新版历史", calls[2] and calls[2].id, disk)
    local function delayed(mode)
        connected, wifi_prompt = false, nil
        plugin[mode](plugin)
        connected = true
        return assert(wifi_prompt)
    end
    local resume = delayed("upload_current")
    resume(); resume()
    eq("原书联网成功仅上传一次", #calls, 3)
    resume = delayed("download_current")
    local doc = plugin.ui.document
    plugin.ui.document = { file = doc.file }
    resume()
    eq("等待联网时关闭重开同一本书，旧下载取消", #calls, 3)
    plugin.ui.document = doc
    resume = delayed("upload_current")
    plugin.server.url = "/elsewhere"
    resume()
    eq("等待联网时更换目标不向新目录上传", #calls, 3)
    resume = delayed("upload_current")
    disk = old
    resume()
    eq("等待联网时同路径换书不上传旧位置", #calls, 3)
    plugin:upload_current()
    plugin:download_current()
    plugin:onCloseDocument()
    eq("阅读中换书后手动同步和关书上传均停止", #calls, 3)
    contains("关书换书提示可操作", shown[#shown].text, "重新打开")
    util.partialMD5 = nil
end

-- ============================================================================
print("== 10. 检查更新的完整请求流程 ==")
-- ============================================================================
do
    local module_names = { "socket.http", "socket", "ltn12", "rapidjson" }
    local old_settings = G_reader_settings
    G_reader_settings = { readSetting = function() return "github" end }
    local saved = {}
    for _, name in ipairs(module_names) do saved[name] = package.loaded[name] end
    local request, decoded, request_count, response_body = nil, nil, 0, '{"tag_name":"v0.3.20-alpha"}'
    local mode = "success"
    package.loaded["socket"] = { skip = function(n, ...) return select(n + 1, ...) end }
    package.loaded["ltn12"] = { sink = { table = function(buffer)
        -- 与真实 ltn12 一样：未传表时内部新建，但调用方必须持有它才能读取正文。
        buffer = buffer or {}
        return function(chunk)
            if chunk then buffer[#buffer + 1] = chunk end
            return 1
        end, buffer
    end } }
    package.loaded["socket.http"] = { request = function(req)
        request_count = request_count + 1
        request = req
        if mode == "exception" then error("TLS handshake failed") end
        req.sink(response_body:sub(1, 12))
        req.sink(response_body:sub(13))
        req.sink(nil)
        if mode == "timeout" then return nil, "timeout" end
        if mode == "forbidden" then return 1, 403, {}, "HTTP/1.1 403 Forbidden" end
        if mode == "missing" then return 1, 404, {}, "HTTP/1.1 404 Not Found" end
        -- headers 和 status 不能被透传成 tonumber 的第二、第三个参数。
        return 1, "200", { ["content-type"] = "application/json" }, "HTTP/1.1 200 OK"
    end }
    package.loaded["rapidjson"] = { decode = function(body)
        decoded = body
        if mode == "invalid_json" then error("bad json") end
        return { tag_name = "v" .. require("_meta").version, assets = {
            { name = "inkbridge.moon.koplugin-v" .. require("_meta").version .. ".zip",
              browser_download_url = "https://example.com/update.zip" },
        } }
    end }
    local function run(check_network)
        shown, last_keyvalue, decoded = {}, nil, nil
        if check_network then new_plugin():check_update() else new_plugin():_do_check_update() end
        return shown[#shown] and shown[#shown].text or ""
    end

    connected = true
    run(true)
    eq("更新请求只发送一次", request_count, 1)
    eq("更新请求使用固定官方 API", request and request.url, require("inkbridge_update").API_URL)
    eq("更新请求只读", request and request.method, "GET")
    eq("更新请求带 User-Agent", request and request.headers["User-Agent"], "inkbridge-koplugin")
    eq("更新请求带 GitHub JSON 类型", request and request.headers.Accept, "application/vnd.github+json")
    eq("HTTP 200 的多返回值不误报网络失败", last_keyvalue and last_keyvalue.title, require("_meta").inkbridge_title .. " · 检查更新")
    eq("多个数据块完整进入 JSON 解码器", decoded, response_body)
    eq("更新页面显示返回版本", row_value(last_keyvalue and last_keyvalue.kv_pairs, "最新版本"), "v" .. require("_meta").version)
    eq("同版本显示已是最新", row_value(last_keyvalue and last_keyvalue.kv_pairs, "状态"), "已是最新")
    eq("同版本不显示下载地址", row_value(last_keyvalue and last_keyvalue.kv_pairs, "下载地址"), nil)

    local install_confirmation
    local current = require("inkbridge_update").version_numbers(require("_meta").version)
    local newer_tag = string.format("v%d.%d.%d", current[1], current[2], (current[3] or 0) + 1)
    local newer_plugin = new_plugin{ _confirm_install_update = function(_, rel) install_confirmation = rel end }
    package.loaded["rapidjson"].decode = function(body)
        decoded = body
        if mode == "invalid_json" then error("bad json") end
        return { tag_name = newer_tag, assets = {
            { name = "inkbridge.moon.koplugin-" .. newer_tag .. ".zip",
              browser_download_url = "https://example.com/update.zip", size = 10,
              digest = "sha256:" .. string.rep("a", 64) },
        } }
    end
    newer_plugin:_do_check_update()
    eq("发现新版进入安装确认", install_confirmation and install_confirmation.tag, newer_tag)

    mode = "timeout"
    local text = run()
    eq("超时不打开更新页面", last_keyvalue, nil)
    eq("失败时不解码残留的部分正文", decoded, nil)
    contains("超时保留诊断原因", text, "timeout")

    mode = "exception"
    text = run()
    eq("网络库抛异常不崩溃、不打开页面", last_keyvalue, nil)
    contains("网络异常保留诊断原因", text, "TLS handshake failed")

    mode = "forbidden"
    text = run()
    contains("HTTP 403 显示服务器状态", text, "403")
    eq("HTTP 403 不作为版本正文解码", decoded, nil)
    mode = "missing"
    contains("HTTP 404 显示服务器状态", run(), "404")

    mode = "invalid_json"
    text = run()
    contains("HTTP 200 的坏 JSON 提示解析失败", text, "没能读懂")
    eq("坏 JSON 不打开更新页面", last_keyvalue, nil)

    mode, connected, wifi_prompt = "success", false, nil
    local before = request_count
    run(true)
    eq("离线时不直接请求 GitHub", request_count, before)
    check("离线检查沿用联网确认", type(wifi_prompt) == "function")
    connected = true
    if wifi_prompt then wifi_prompt() end
    eq("联网确认后才发送请求", request_count, before + 1)
    eq("联网确认后的正文仍完整", decoded, response_body)

    for _, name in ipairs(module_names) do package.loaded[name] = saved[name] end
    G_reader_settings = old_settings
end

print("== 更新下载失败与安装异常防止闪退 ==")
do
    local modules = { "socket.http", "ltn12", "socketutil", "inkbridge_update_install" }
    local saved = {}
    for _, name in ipairs(modules) do saved[name] = package.loaded[name] end
    local mode, resets, installs, requests = "403", 0, 0, 0
    package.loaded["ltn12"] = {}
    package.loaded["socketutil"] = {
        set_timeout = function() end,
        reset_timeout = function() resets = resets + 1 end,
    }
    package.loaded["inkbridge_update_install"] = { install = function(path)
        installs = installs + 1
        local file = assert(io.open(path, "rb"))
        local body = file:read("*a"); file:close()
        assert(body == "zip", "安装前下载文件必须关闭并完整落盘")
        if mode == "install_exception" then error("archive library unavailable") end
        return true
    end }
    package.loaded["socket.http"] = { request = function(req)
        requests = requests + 1
        assert(req.sink("zip"))
        if mode ~= "no_eof" then assert(req.sink(nil)); assert(req.sink(nil)) end
        if mode == "exception_after_close" then error("connection interrupted") end
        if mode == "timeout_after_close" then return nil, "timeout" end
        if mode == "403" then return 1, 403 end
        if mode == "404" then return 1, 404 end
        if mode == "failed_200" then return nil, 200 end
        return 1, 200
    end }
    local rel = { tag = "v1.0", asset_name = "inkbridge.moon.koplugin-v1.0.zip",
        asset_url = "https://github.com/9990ex/inkbridge.koplugin/releases/download/v1.0/inkbridge.moon.koplugin-v1.0.zip",
        asset_size = 3, asset_digest = "sha256:" .. string.rep("a", 64) }
    local archive = require("datastorage"):getDataDir() .. "/inkbridge-update/" .. rel.asset_name
    for _, value in ipairs({ "403", "404", "exception_after_close", "timeout_after_close" }) do
        mode = value
        local safe, ok, err = pcall(InkBridge._install_update, new_plugin(), rel)
        check("网络结束回调后仍安全报告失败：" .. value, safe and ok == false, safe and err or ok)
        check("失败路径清理下载文件：" .. value, not file_exists(archive))
        check("失败保留真实网络错误：" .. value, safe and type(err) == "string"
            and (err:find(value:match("^%d+$") or (value == "exception_after_close" and "connection interrupted" or "timeout"), 1, true)))
    end
    eq("失败网络请求不安装插件", installs, 0)
    eq("失败网络请求恢复超时设置", resets, 4)
    mode = "failed_200"
    local safe, ok = pcall(InkBridge._install_update, new_plugin(), rel)
    check("HTTP 200 但传输失败时不安装", safe and ok == false and installs == 0)
    for _, value in ipairs({ "success", "no_eof" }) do
        mode = value
        local safe, ok = pcall(InkBridge._install_update, new_plugin(), rel)
        check("官方地址可完成下载及安装：" .. value, safe and ok == true)
    end
    local original_url, before = rel.asset_url, requests
    for _, url in ipairs({
        "https://github.com/other/repo/releases/download/v0.3.32-alpha/a.zip",
        "https://github.com.evil.example/9990ex/inkbridge.koplugin/releases/download/a.zip",
        "http://github.com/9990ex/inkbridge.koplugin/releases/download/a.zip",
    }) do
        rel.asset_url = url
        local safe, ok, err = pcall(InkBridge._install_update, new_plugin(), rel)
        check("非官方下载地址明确拒绝且不抛异常", safe and ok == false and err:find("不是官方", 1, true))
    end
    eq("非官方地址不发起网络请求", requests, before)
    rel.asset_url = original_url
    mode = "install_exception"
    local plugin = new_plugin()
    plugin:_confirm_install_update(rel)
    local safe = pcall(confirm_cb)
    check("安装器异常不逃逸到UI循环", safe)
    contains("安装器异常显示可诊断失败原因", shown[#shown].text, "archive library unavailable")
    local ui, life = require("ui/uimanager"), require("inkbridge_lifecycle")
    local original, broadcast, cleaned, restarted = ui.restartKOReader, ui.broadcastEvent
    ui.restartKOReader = function() restarted = life.exiting and cleaned end
    ui.broadcastEvent = function(_, event)
        if event.name == "Restart" then plugin:onRestart(); ui:restartKOReader() end
    end
    plugin._install_update = function() return true end
    plugin:_confirm_install_update(rel)
    confirm_cb()
    life.watch(function() cleaned = true end)
    confirm_cb()
    check("更新后立即重启先清理任务", restarted)
    life.exiting, ui.restartKOReader, ui.broadcastEvent = false, original, broadcast
    os.remove(archive)
    for _, name in ipairs(modules) do package.loaded[name] = saved[name] end
end

-- 收尾：清掉测试用的设置目录
if is_windows then
    os.execute('rmdir /s /q "' .. SETTINGS_DIR .. '" 2>' .. null_device)
else
    os.execute('rm -rf "' .. SETTINGS_DIR .. '" 2>' .. null_device)
end

do
    local previous = G_reader_settings
    local settings = {}
    G_reader_settings = {
        readSetting = function(_, key) return settings[key] end,
        saveSetting = function(_, key, value) settings[key] = value end,
        delSetting = function(_, key) settings[key] = nil end,
    }
    local plugin = new_plugin()
    local menu = plugin:_display_menu()
    eq("阅读显示首项为手动彩屏开关", menu[1].text, "彩屏设备")
    eq("彩屏开关默认不勾选", menu[1].checked_func(), false)
    eq("默认显示空复选框", menu[1].text_func(), "▢ 彩屏设备")
    check("阅读显示保留原生入口", menu[2] ~= nil)
    local old_device = package.loaded.device
    for _, model in ipairs({"KindlePaperWhite6", "KindlePaperWhite3", "Android", "Unknown"}) do
        package.loaded.device = { model = model }
        check(model .. " 看板独立于正文显示", not item_index(plugin:_display_menu(), "锁屏数据看板")
            and type(plugin._dashboard_menu) == "function")
    end
    plugin:onSuspend(); plugin:onResume()
    check("默认浏览设置与休眠不加载看板模块", not package.loaded.inkbridge_dashboard)
    package.loaded.device = old_device
    local sync = plugin:_sync_menu()
    eq("直接选择同步目录", sync[1].text, "墨桥同步目录")
    check("同步设置不再单列扫码配置", not item_index(sync, "手机扫码配置"))
    for i, label in ipairs({"墨桥同步目录", "设备名称", "开书时核对云端进度", "上传时写回静读天下",
        "兼容平台", "静读天下同步目录", "TXT 设备与缩进", "手动选择进度文件"}) do
        eq("同步设置按关联排列" .. i, sync[i].text, label)
    end
    check("写回开关与自动核对并列", sync[3].checked_func() and sync[4].checked_func())
    check("四种 TXT 配置可达", #sync[7].sub_item_table_func() == 4)
    eq("同步设置末项显示 IPv6 自动配置", sync[9].text, "IPv6 自动配置")
    local items = {}
    plugin:addToMainMenu(items)
    local admin = items.inkbridge.sub_item_table_func()[5]
    eq("未配置时也能进后台", admin.text, "Web 后台")
    settings.inkbridge_webdav_server = { type = "webdav" }
    plugin.server = settings.inkbridge_webdav_server
    eq("已配置时仍能进后台", items.inkbridge.sub_item_table_func()[5].text, "Web 后台")
    check("打开菜单不启动接收服务", not package.loaded.inkbridge_mobile)
    local opens, stops = 0, 0
    package.loaded.inkbridge_mobile = { open = function(p) if p == plugin then opens = opens + 1 end end,
        stop = function() stops = stops + 1 end }
    admin.callback()
    eq("只有主动点击才打开", opens, 1)
    local v6 = require("inkbridge_ipv6")
    local configure, attempts = v6.configure, 0
    local ui, task = require('ui/uimanager')
    local schedule, unschedule = ui.scheduleIn, ui.unschedule
    ui.scheduleIn = function(_, sec, fn) assert(not task and sec == 2); task = fn end
    ui.unschedule = function(_, fn) assert(task == fn); task = nil end
    v6.configure = function() attempts = attempts + 1; return '等待接口', nil, false end
    plugin:onNetworkDisconnected(); plugin:onSuspend(); plugin:onEnterStandby()
    eq("离线和休眠不启用 IPv6", attempts, 0)
    plugin:onResume(); plugin:onNetworkConnected()
    eq("唤醒、联网各检查一次 IPv6", attempts, 2)
    plugin:onOutOfScreenSaver()
    eq("退出屏保也触发 IPv6 恢复", attempts, 3)
    plugin:onCloseWidget()
    check('切换窗口不打断接口恢复',task ~= nil)
    plugin:onExit(); plugin:onRestart()
    eq("六条退出路径关闭接收", stops, 6)
    eq("恢复不重开接收", opens, 1)
    package.loaded.inkbridge_mobile = nil
    local life = require("inkbridge_lifecycle")
    plugin:onNetworkConnected()
    check("退出后联网事件不会重开接口任务", not task)
    for _, event in ipairs({'onNetworkDisconnected','onSuspend','onEnterStandby','onExit','onRestart'}) do
        -- 每种退出事件使用独立的宿主生命周期。
        life.exiting, life.suspended = false, false
        plugin:onNetworkConnected()
        local old = assert(task)
        plugin[event](plugin); old()
        eq(event..' 撤销任务且旧回调失效', task, nil)
    end
    life.exiting = false
    plugin:onNetworkConnected()
    settings[v6.setting] = true
    plugin:ipv6_settings(); confirm_cb()
    check('取消授权立即撤销任务',not task and not settings[v6.setting])
    v6.configure, ui.scheduleIn, ui.unschedule = configure, schedule, unschedule
    local sources = plugin:_about_menu()
    check("关于墨桥提供使用说明", sources[2].setting_text == "使用说明" and not sources[2].callback)
    check("项目主页仅显示 GitHub 来源", sources[3].text:find(require('inkbridge_update').HOMEPAGE, 1, true)
        and sources[3].text:find("更新来源：GitHub Release",1,true))
    check("提供开源许可，无切换源入口", #sources == 4 and sources[4].text:find("GPL-3.0",1,true))
    -- 本组仅核对主菜单委托；真实安装/颜色/刷新由 reading_skin_spec 覆盖。
    local skin = require("inkbridge_reading_skin")
    local old_set = skin.setColorDevice
    skin.setColorDevice = function(on) settings[skin.DEVICE_SETTING] = on end
    menu[1].callback()
    eq("点击开启彩屏", menu[1].checked_func(), true)
    eq("开启显示勾选标志", menu[1].text_func(), "✓ 彩屏设备")
    menu[1].callback()
    eq("再次点击关闭彩屏", menu[1].checked_func(), false)
    skin.setColorDevice = old_set
    G_reader_settings = previous
end

do
    local previous, original_list = G_reader_settings, WebDAV.list_history
    local clock, original_time = 100, package.loaded["ui/time"]
    package.loaded["ui/time"] = { boottime_or_monotonic = function() return clock end, s = function(t) return t end }
    local settings, remote_time, prompts = {}, 100, 0
    G_reader_settings = {
        readSetting = function(_, key) return settings[key] end,
        saveSetting = function(_, key, value) settings[key] = value end,
    }
    local entry = { book_id = string.rep("a", 32) }
    local p = new_plugin()
    p._book_context = function() return entry end
    local peeks, lists = 0, 0
    p._auto_check_moon = function() peeks = peeks + 1 end
    p.device_label = "kpw6"
    local offered
    p._ask_remote_update = function(_, _, updates) prompts = prompts + 1; offered = updates end
    local success, records = true, true
    WebDAV.list_history = function(_, _, cb)
        lists = lists + 1
        cb(success, records and {
            {text="book-1201-120000-kpw6.aaaaaaaa.InkBridge.txt", url="/sync/self", modification=remote_time},
            {text="book-1201-120000-Phone.aaaaaaaa.InkBridge.txt", url="/sync/r", modification=remote_time},
        } or {})
    end
    connected = true
    p:_auto_check_remote()
    eq("当前设备记录不提示", prompts, 0)
    eq("首次读取建立设备基线", p:_get_seen(entry.book_id).Phone, 100)
    eq("首次读取不打扰", prompts, 0)
    local reopened = new_plugin{ _book_context = p._book_context, _auto_check_moon = p._auto_check_moon }
    for _, delay in ipairs({0, 30, 599}) do
        clock = 100 + delay
        reopened:_auto_check_remote()
        check("重开书跨实例限频："..delay, peeks == 1 and lists == 1)
    end
    clock = 700; remote_time = 200
    p:_auto_check_remote()
    check("恰好十分钟后两路恢复", lists == 2 and peeks == 2)
    eq("远端变化后提示", prompts, 1)
    eq("未操作确认框前不提前吞掉新版本", p:_get_seen(entry.book_id).Phone, 100)
    eq("提示携带最新服务器时间", offered and offered[1].time, 200)
    local download, jump = WebDAV.download, WebDAV.confirm_jump
    WebDAV.download=function(_,_,cb) cb(false,nil,"timeout") end
    InkBridge._ask_remote_update(p,entry,offered); confirm_cb()
    eq("下载失败不吞更新",p:_get_seen(entry.book_id).Phone,100)
    WebDAV.download=function(_,_,cb) cb(true,entry) end
    WebDAV.confirm_jump=function() return nil end
    InkBridge._ask_remote_update(p,entry,offered); confirm_cb()
    eq("定位失败不吞更新",p:_get_seen(entry.book_id).Phone,100)
    WebDAV.confirm_jump=function(_,_,opts) opts.on_applied(); return true end
    InkBridge._ask_remote_update(p,entry,offered); confirm_cb()
    eq("成功跳转后更新基线",p:_get_seen(entry.book_id).Phone,200)
    p:_set_seen(entry.book_id,{Phone=100})
    WebDAV.download, WebDAV.confirm_jump=download,jump
    InkBridge._ask_remote_update(p, entry, offered)
    shown[#shown].cancel_callback()
    eq("忽略后记录已看过的新时间", p:_get_seen(entry.book_id).Phone, 200)
    clock = clock + 600
    p:_auto_check_remote()
    eq("同版本不重复提示", prompts, 1)
    clock = clock + 600; success = false
    p:_auto_check_remote()
    eq("读取失败不改基线", p:_get_seen(entry.book_id).Phone, 200)
    clock = clock + 600; success = true; records = false
    p:_auto_check_remote()
    eq("空历史不清空已有基线", p:_get_seen(entry.book_id).Phone, 200)
    reopened.server.url = "/second"
    reopened:_auto_check_remote()
    check("更换目录不沿用旧限频", lists == 6 and peeks == 6)
    reopened._book_context = function() return { book_id = string.rep("b",32) } end
    reopened:_auto_check_remote()
    check("另一本书独立核对", lists == 7 and peeks == 7)
    local current
    reopened._book_context = function() return {book_id=current} end
    for i=1,65 do current = string.format("%032x", i); reopened:_auto_check_remote() end
    reopened:_auto_check_remote()
    check("最近一项仍限频", lists == 72 and peeks == 72)
    current = string.format("%032x", 1)
    reopened:_auto_check_remote()
    check("超过64项淘汰最早记录", lists == 73 and peeks == 73)
    package.loaded["ui/time"] = original_time
    local ms=require("inkbridge_moonsync")
    local position,import=ms.local_position,ms.import_from_moon
    ms.local_position=function() return nil end
    local pending
    ms.import_from_moon=function(_,opts) pending=opts.on_applied end
    p:_offer_moon_update(entry,{po={star=2,hash=3}},"inkbridge_moon_fp:test","2#3")
    confirm_cb()
    eq("静读天下尚未定位不改变指纹",settings["inkbridge_moon_fp:test"],nil)
    assert(pending)()
    eq("静读天下完成跳转才更新指纹",settings["inkbridge_moon_fp:test"],"2#3")
    ms.local_position,ms.import_from_moon=position,import
    G_reader_settings, WebDAV.list_history = previous, original_list
end

do
    local previous, remove = G_reader_settings, os.remove
    local kv={inkbridge_library_webdav_server={type="webdav",password="dummy"},inkbridge_library_downloads={},
        inkbridge_library_keep_files={["/books/sample.epub"]=true},
        ["inkbridge_seen:sample"]={},["inkbridge_moon_fp:sample"]="1#2",inkbridge_library_local_folder="/books",cloudstorage={}}
    G_reader_settings={data=kv,readSetting=function(_,k)return kv[k] end,delSetting=function(_,k)kv[k]=nil end,
        saveSetting=function(_,k,v)kv[k]=v end}
    os.remove=function() return true end
    local p=new_plugin()
    p:deletePluginSettings()
    check("删除设置清除两套插件凭据",not p.server and not require("inkbridge_library").target(p))
    check("清除来源与已见状态，保留宿主账号",not kv.inkbridge_library_downloads and not kv["inkbridge_seen:sample"] and not kv.inkbridge_library_local_folder and kv.cloudstorage)
    check("删除设置清除静读天下指纹",not kv["inkbridge_moon_fp:sample"])
    check("删除设置清除文件保留标记及其中的本地路径",kv.inkbridge_library_keep_files == nil)
    G_reader_settings, os.remove = previous, remove
end
do
    local life, starts = require("inkbridge_lifecycle"), 0
    connected = true
    for _, event in ipairs({"onExit", "onRestart"}) do
        local p = new_plugin{ _book_context = function() starts = starts + 1; return {} end,
            _sync = function() starts = starts + 1 end }
        p[event](p)
        p:onCloseDocument()
        check(event.." 后下一帧关书不采集、不暂存、不上传", starts == 0 and not p._pending_uploads)
        life.exiting = false
    end
end
print(string.format("\n合计：%d 通过，%d 失败", passed, failed))
if failed > 0 then os.exit(1) end
print("全部通过。")
