-- main.lua 是 KOReader 加载插件时的主入口。
--
-- 这个文件负责三件事：
-- 1. 创建 InkBridge 插件对象；
-- 2. 在 KOReader 工具菜单中添加 InkBridge 菜单；
-- 3. 把“读取位置”和“WebDAV 同步”两个模块连接起来。
--
-- 具体的 JSON 读写放在 inkbridge_state.lua，WebDAV 调用放在
-- inkbridge_webdav.lua。这样主程序不会把所有代码挤在一个文件里。

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Material = require("inkbridge_material")
local InfoMessage = Material.widget("infomessage")
local InputDialog = Material.widget("inputdialog")
local ConfirmBox = Material.widget("confirmbox")
local DataStorage = require("datastorage")
local NetworkMgr = require("ui/network/manager")

local State = require("inkbridge_state")
local WebDAV = require("inkbridge_webdav")
local Meta = require("_meta")
local Moonsync = require("inkbridge_moonsync")
local Update = require("inkbridge_update")
local ReadingSkin = require("inkbridge_reading_skin")
local IPv6 = require("inkbridge_ipv6")
local Life = require("inkbridge_lifecycle")

-- KOReader 插件通常继承 WidgetContainer。
-- extend{} 会创建一个可以接收 KOReader 生命周期事件的插件类。
local InkBridge = WidgetContainer:extend{}
InkBridge.name = "inkbridge"
InkBridge._background_history = true

-- 文件管理器和阅读器共用一个看板会话。默认启动时不加载看板模块。
local dashboard

local function dashboardEvent(name)
    if dashboard then pcall(dashboard[name]) end
end

local function stopMobile()
    local mobile = package.loaded.inkbridge_mobile
    if mobile then mobile.stop(true) end -- 休眠、退出等生命周期事件不触发书库重扫。
end

-- IPv6 属于系统接口。关书或切换窗口只结束当前 Web 后台，不打断已开始的联网复查。
local function stopNetworkTasks()
    Life.invalidate()
    local background = package.loaded.inkbridge_background
    if background then background.stop() end
    IPv6.cancel()
    stopMobile()
end

function InkBridge:onSuspend()
    Life.suspended = true
    stopNetworkTasks()
    dashboardEvent("suspend")
end
InkBridge.onNetworkDisconnected = stopNetworkTasks
InkBridge.onEnterStandby = stopNetworkTasks
InkBridge.onCloseWidget = stopMobile
function InkBridge:onNetworkConnected() if Life.active() then IPv6.reconnect() end end
function InkBridge:onResume()
    Life.suspended = false
    dashboardEvent("resume")
    if Life.active() then IPv6.reconnect() end
end
InkBridge.onOutOfScreenSaver = InkBridge.onResume
function InkBridge:stopPlugin() stopNetworkTasks(); dashboardEvent("stop") end
function InkBridge:onExit()
    -- ReaderMenu 下一帧才派发 CloseDocument，此时不能再暂存或启动上传。
    Life.exiting = true
    self:stopPlugin()
end
InkBridge.onRestart = InkBridge.onExit

local function show(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 4 })
end

-- 状态页只需让用户认出同步目标。KOReader 通常把凭据拆开存，但仍防御性地
-- 去掉地址中可能出现的 user:password@ 前缀，避免纯展示页泄露凭据。
local function display_webdav_target(server)
    local name = server and server.name
    if type(name) == "string" and name ~= "" then return name end

    local address = type(server and server.address) == "string" and server.address or ""
    local scheme = address:find("://", 1, true)
    if scheme then
        local authority_start = scheme + 3
        local slash = address:find("/", authority_start, true)
        local authority_end = slash and slash - 1 or #address
        local at, search_start = nil, authority_start
        while true do
            local next_at = address:find("@", search_start, true)
            if not next_at or next_at > authority_end then break end
            at = next_at
            search_start = next_at + 1
        end
        if at then
            address = address:sub(1, authority_start - 1) .. address:sub(at + 1)
        end
    end
    return address ~= "" and address or "已设置 WebDAV 目标"
end

-- 文件名片段清洗：替换掉文件系统不接受的字符，并做长度限制。
-- 长度必须**按字符**截断：按字节截断会把一个汉字劈成半个，
-- 生成非法 UTF-8 文件名（State._utf8_sub 是为此写的）。
local function safe_filename_component(value, fallback, max_chars)
    value = tostring(value or "")
    value = value:gsub("[\\/:*?\"<>|]", "_"):gsub("[%c]", "_")
    if value == "" then value = fallback end
    return State._utf8_sub(value, max_chars or 40)
end

-- 设备名默认值:尽量读**设备型号**,读不到才退回 "KOReader"。
--
-- 设备名用于展示和兼容旧记录。新版来源以稳定 ID 区分。
--
-- 取值顺序:
--   1. Android:先试 android.prop.model(ro.product.model,手机"设置→关于"里那个)。
--      KOReader 自己的 Device.model 用的是 android.prop.product(ro.product.name),
--      常常只是代号(一加 13 可能是 "PJZ110")。两个都能区分设备,但前者更好认;
--   2. 其它平台:Device.model —— Kindle 会给出很细的型号(KindlePaperWhite6 /
--      KindleScribe),Kobo 给出 Kobo_luna 这种;
--   3. 都拿不到 → "KOReader"。
--
-- 整段 pcall 包住:拿不到型号只是名字不好听,**绝不能让插件起不来**。
-- 型号不好看时用户可以自己改(见 set_device_label)。
local function detect_device_model()
    local ok_dev, dev = pcall(require, "device")
    if ok_dev and type(dev) == "table" then
        local ok_a, android = pcall(require, "android")
        if ok_a and type(android) == "table" and type(android.prop) == "table" then
            local nice = android.prop.model
            if type(nice) == "string" and nice ~= "" then return nice end
        end

        local model = dev.model
        if type(model) ~= "string" and type(dev.info) == "function" then
            local ok_i, got = pcall(dev.info, dev)
            if ok_i then model = got end
        end
        if type(model) == "string" and model ~= "" then return model end
    end
    return nil
end

function InkBridge._promote_menu_tab(menu)
    local tabs = menu and menu.tab_item_table
    if type(tabs) ~= "table" then return false end
    local function take_item(items, id)
        for i, item in ipairs(items or {}) do
            if type(item) == "table" then
                if item.id == id then return table.remove(items, i) end
                local found = take_item(item.sub_item_table, id)
                if found then return found end
            end
        end
    end
    local changed = false
    for position, spec in ipairs({
        { id = "inkbridge", marker = "_inkbridge_tab" },
        { id = "inkbridge_book", marker = "_inkbridge_book_tab" },
    }) do
        local existing
        for index, tab in ipairs(tabs) do
            if tab[spec.marker] then existing = index; break end
        end
        if existing then
            if existing ~= position then
                local tab = table.remove(tabs, existing)
                table.insert(tabs, math.min(position, #tabs + 1), tab)
                changed = true
            end
        else
            local item
            for _, tab in ipairs(tabs) do
                item = take_item(tab, spec.id)
                if item then break end
            end
            if item then
                local contents = item.sub_item_table_func and item.sub_item_table_func() or item.sub_item_table or {}
                local tab = { icon = item.icon, remember = item.remember, _inkbridge_grid = true,
                    _inkbridge_items = item.sub_item_table_func, [spec.marker] = true }
                for _, child in ipairs(contents) do tab[#tab + 1] = child end
                table.insert(tabs, math.min(position, #tabs + 1), tab)
                changed = true
            end
        end
    end
    return changed
end

function InkBridge._install_menu_promoter(menu)
    if not menu or menu._inkbridge_tab_promoter or type(menu.onShowMenu) ~= "function" then
        return false
    end
    local show_menu = menu.onShowMenu
    menu.onShowMenu = function(menu_instance, ...)
        if menu_instance.tab_item_table == nil
                and type(menu_instance.setUpdateItemTable) == "function" then
            menu_instance:setUpdateItemTable()
        end
        InkBridge._promote_menu_tab(menu_instance)
        return show_menu(menu_instance, ...)
    end
    menu._inkbridge_tab_promoter = true
    return true
end

-- 暴露出来只为**可测试**:型号探测有一堆分支(安卓 / 通用 / info() / 都没有),
-- 而这些分支在真机上只能碰运气遇到。前面加下划线表示"不是给别的模块用的"。
InkBridge._detect_device_model = detect_device_model

local function hex(value)
    return (value:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local sequence = 0
local function unique_tag()
    sequence = sequence + 1
    local f = io.open("/dev/urandom", "rb")
    local bytes = f and f:read(8)
    if f then f:close() end
    local seed = bytes and #bytes == 8 and hex(bytes) or string.format("%08x%08x",os.time(),math.random(0,0x7fffffff))
    return string.format("%04x",sequence % 65536) .. seed
end

-- 插件初始化：读取设备身份和已经保存的 WebDAV 配置。
local instances = setmetatable({}, {__mode="k"})
function InkBridge:init()
    instances[self] = true
    ReadingSkin.install()
    self.device_id = G_reader_settings:readSetting("inkbridge_device_id")
    if not self.device_id or self.device_id == "" then
        self.device_id = unique_tag()
        G_reader_settings:saveSetting("inkbridge_device_id", self.device_id)
    end

    -- 设备名:**只有用户自己设过**才用它,否则自动读型号。
    -- init 里刻意不给 readSetting 传默认值 —— 传了"KOReader"就等于替用户设了一次,
    -- 从此再也走不到自动检测(老用户会永远卡在那个假默认值上)。
    self.device_label = G_reader_settings:readSetting("inkbridge_device_label")
    if not self.device_label or self.device_label == "" then
        self.device_label = detect_device_model() or "KOReader"
    end

    self.server = G_reader_settings:readSetting("inkbridge_webdav_server")
    if self.ui and not self.ui.document and Life.active() then IPv6.reconnect() end
    local board = G_reader_settings:readSetting("inkbridge_dashboard")
    if type(board) == "table" and board.enabled == true then
        pcall(function()
            dashboard = require("inkbridge_dashboard")
            dashboard.install(self)
        end)
    end

    self:_install_menu_icon()
    require("inkbridge_menu").install()

    -- 仅仅被 PluginLoader 识别，还不会自动出现在阅读菜单里。
    -- ReaderMenu 只会调用已经注册到 registered_widgets 的插件的
    -- addToMainMenu 方法，所以这里必须显式注册自己。
    if self.ui and self.ui.menu then
        local menu = self.ui.menu
        menu:registerToMainMenu(self)
        local ReaderMenu = require("apps/reader/modules/readermenu")
        local FileManagerMenu = require("apps/filemanager/filemanagermenu")
        InkBridge._install_menu_promoter(ReaderMenu)
        InkBridge._install_menu_promoter(FileManagerMenu)
    end
    -- 首页独立、按需加载；默认不改变原有启动选择。
    if self.ui and not self.ui.document then require("inkbridge_home").attach(self) end
end

function InkBridge:_install_menu_icon()
    local ok, err = pcall(function()
        local util = require("util")
        local icons = DataStorage:getDataDir() .. "/icons"
        util.makePath(icons)
        for _, name in ipairs({ "inkbridge-bridge.png", "inkbridge-ink.png" }) do
            local target = icons .. "/" .. name
            local source = assert(io.open(self.path .. "/" .. name, "rb"))
            local data = source:read("*a")
            source:close()
            local installed = io.open(target, "rb")
            local current = installed and installed:read("*a")
            if installed then installed:close() end
            if current ~= data then
                local installed, write_err = require("inkbridge_fileio").write(target, data)
                assert(installed, write_err)
            end
        end
    end)
    if not ok then
        local logger_ok, logger = pcall(require, "logger")
        if logger_ok then logger.warn("InkBridge: cannot install menu icon", err) end
    end
end

-- WebDAV 同步服务要求我们先提供一个本地文件。
-- 这里创建一个只用于临时上传的目录，不放用户的原书或 Moon+ 文件。
function InkBridge:_staging_dir()
    local dir = DataStorage:getSettingsDir() .. "/inkbridge/staging"
    require("util").makePath(dir)
    return dir
end

-- 组装“当前书籍的同步上下文”。
-- 返回的 entry 会包含书籍哈希、页码、百分比和 xpointer。
function InkBridge:_book_context()
    local ui = self.ui
    if not ui or not ui.document or not ui.document.file then return nil, "No book is open" end
    local entry, err = State.read_position(ui)
    if not entry then return nil, err end
    local id, id_err = State.book_id(ui.document.file, ui)
    if not id then return nil, id_err end
    entry = State.with_identity(entry, id, self.device_id, self.device_label)
    return entry
end

-- 生成对用户友好的文件名前缀。短哈希仍保留，用来区分同名书籍；
-- 书名只来自当前打开的文件名，不上传完整本地路径。
function InkBridge:_history_prefix(entry)
    local short_id = tostring(entry.book_id):sub(1, 8)
    -- 这个短哈希必须在所有设备上一致，才能发现其他设备上传的记录。
    return short_id
end

-- 生成云端历史文件名：<书名>-MMDD-HHMMSS-IB<来源>_<本次标识>-<设备名>.<短哈希>.InkBridge.txt
--
-- 每一段的用途（要改名请先看完）：
--   * 书名    —— 只给人看。云端目录里有很多本书，浏览时要认得出。
--   * 时间    —— 只给人看。MMDD-HHMMSS：可读、可按字典序排、纯 ASCII。
--                旧格式是 %d%H日%M分%S秒（“日+时”），**不含月份** ——
--                9 月 6 日和 10 月 6 日会生成一模一样的名字；而且“日/分/秒”
--                三个汉字本身多占 9 字节。
--   * 设备名  —— 只给人看。同一本书在几台设备上都读过时用来区分。
--                曾经还拼上设备 ID 尾四位（如 c7t8147），那是多余的：
--                设备名已经在前面，没有任何逻辑读它。
--   * 短哈希  —— **机器用，不能去掉**。它是 partialMD5 的前 8 位，另一台设备
--                就是靠它筛出“同一本书”的历史记录（见 is_inkbridge_record）。
--   * .InkBridge.txt —— 命名空间标记 + 扩展名。扩展名必须是 .txt：
--                KOReader 的 WebDAV 列表按“是否为可打开的文档类型”过滤，
--                .json 之类默认根本不显示（除非打开 show_unsupported）。
function InkBridge:_history_name(entry)
    local timestamp = os.date("%m%d-%H%M%S", tonumber(entry.updated_at) or os.time())
    local device_label = safe_filename_component(self.device_label, "KOReader",
                                                 InkBridge.DEVICE_LABEL_MAX)
    local name = safe_filename_component(entry.book_name, "book", 40)
    local id = self.device_id
    if type(id) ~= "string" or id == "" or #id > 32 then return nil end
    local stem = "-" .. timestamp .. "-IB" .. hex(id) .. "_" .. unique_tag() .. "-"
    local suffix = stem .. device_label
        .. "." .. self:_history_prefix(entry) .. ".InkBridge.txt"
    -- 文件系统通常限制单段 255 字节，写入时还要追加 .tmp。
    if #suffix > 245 then
        suffix = stem .. State._utf8_sub(device_label,24) .. "." .. self:_history_prefix(entry) .. ".InkBridge.txt"
    end
    local keep = State._utf8_len(name)
    while #name + #suffix > 250 and keep > 0 do
        keep = keep - 1
        name = State._utf8_sub(name, keep)
    end
    if name == "" then return nil end
    return name .. suffix
end

-- 设备名最长多少字符。**别改小**:Kindle 的型号名很长 ——
-- KindlePaperWhite5SE 与 KindlePaperWhite6 截断到 16 位会都变成
-- "KindlePaperWhit",两台不同设备就撞成同一台了(记录靠设备名区分来源)。
InkBridge.DEVICE_LABEL_MAX = 32

-- 设备名会写进云端记录的文件名,所以这里必须按**字符**截断(State._utf8_sub):
-- 按字节截断会把一个汉字劈成半个,生成非法 UTF-8 文件名。
function InkBridge:set_device_label()
    local auto = detect_device_model() or "KOReader"
    local dialog
    dialog = InputDialog:new{
        title = "修改设备名称",
        description = "设备名称会显示在云端历史记录的文件名中，用来区分是**哪台设备**"
            .. "上传的 —— 两台设备同名的记录会被当成同一台。\n"
            .. "本机读到的型号：" .. auto .. "\n"
            .. "留空并保存 = 恢复用型号自动命名。",
        input = self.device_label or auto,
        buttons = {{
            { text = "取消", callback = function() UIManager:close(dialog) end },
            { text = "保存", is_enter_default = true, callback = function()
                local label = dialog:getInputText()
                label = label and label:gsub("^%s+", ""):gsub("%s+$", "") or ""
                UIManager:close(dialog)
                if label == "" then
                    -- 留空 = 交回给自动命名。必须**删掉**设置项,不能存成 "KOReader",
                    -- 否则下次 init 走不到自动检测。
                    G_reader_settings:delSetting("inkbridge_device_label")
                    self.device_label = auto
                    show("墨桥：已恢复用设备型号命名 —— " .. auto)
                else
                    self.device_label = label
                    G_reader_settings:saveSetting("inkbridge_device_label", label)
                    show("墨桥：设备名称已保存。")
                end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 让用户指定静读天下的云同步目录。
--
-- 主路径是**借 KOReader 自己的云浏览器**:从「墨桥同步目录」那台服务器开始浏览,
-- 长按要用的那一层 → 确认。用户熟悉那个界面,排序/编码/断网提示都由 KOReader 负责 ——
-- 自己再写一个"一层一层点"的浏览器,只会多一处与真实行为错开的可能。
--
-- 云存储不可用(旧版或被裁剪)时退回手动输入,不让"选目录"彻底没有入口。
-- 仍然刻意**不做自动探测**:目录猜错会读到别的书的进度,而用户几乎不可能察觉。
function InkBridge:set_moon_dir()
    local handled = WebDAV.pick_folder(self, function(chosen)
        local _, msg = Moonsync.apply_dir_choice(self, chosen)
        if msg then show(msg) end
    end)
    if handled then return end
    Moonsync.ask_dir()
end

-- 只读下载用的本地临时文件。
--
-- 名字刻意用纯 ASCII，而不是沿用远端文件名（那是中文）：
-- LuaJIT 在 Windows 上通过 ANSI 代码页打开文件，含中文的本地路径会直接报
-- “Illegal byte sequence”。设备端是 Linux/UTF-8，本来不受影响，但没有理由
-- 为了一个临时文件把这件事变成平台陷阱。
-- 同一时刻只会进行一次下载（用户手动触发），固定名字不存在冲突。
function InkBridge:_download_staging_path()
    return self:_staging_dir() .. "/download-" .. unique_tag() .. ".tmp"
end

-- 等待联网和请求期间都要防止配置被原地改到另一目标。
local function capture_target(self)
    local epoch = Life.epoch
    local target_server = {}
    local has_server_table = type(self.server) == "table"
    if has_server_table then
        for key, value in pairs(self.server) do target_server[key] = value end
    end
    local function target_unchanged()
        if not Life.active(epoch) then return false end
        if not has_server_table then return self.server == nil end
        if type(self.server) ~= "table" then return false end
        for key, value in pairs(target_server) do
            if self.server[key] ~= value then return false end
        end
        for key in pairs(self.server) do
            if target_server[key] == nil then return false end
        end
        return true
    end
    return target_server, target_unchanged
end

-- 发起一次手动上传或只读下载。
function InkBridge:_sync(entry, mode, options)
    local epoch = Life.epoch
    if not Life.active(epoch) then return end
    local target_server, target_unchanged = capture_target(self)
    local initial_doc = self.ui and self.ui.document
    local client = setmetatable({ server = target_server, _inkbridge_original_plugin = self,
        _target_valid = target_unchanged }, { __index = self })
    local function stop_if_changed()
        if not Life.active(epoch) then return true end
        if mode=="download" and initial_doc and (not self.ui or self.ui.document~=initial_doc or self._close_upload_started) then return true end
        if target_unchanged() then return false end
        show("墨桥：WebDAV 目标已变化，已停止后续操作。")
        return true
    end
    if mode == "download" then
        entry.home_chapter = require("inkbridge_home_history").captureChapter(self.ui, entry)
        local prefix = self:_history_prefix(entry)
        WebDAV.list_history(client, prefix, function(ok, entries, list_err)
            if stop_if_changed() then return end
            if not ok then
                show("墨桥：读取云端历史记录失败 —— " .. WebDAV.describe_error(list_err))
                return
            end

            if #entries == 0 then
                -- 兼容 0.1.x 只写一份哈希文件的旧记录
                local legacy_name = "inkbridge-progress-" .. entry.book_id .. ".json"
                local legacy = (client.server.url or "")
                legacy = legacy == "" and legacy_name or legacy .. "/" .. legacy_name
                WebDAV.download(client, legacy, function(legacy_ok, remote, legacy_err)
                    if stop_if_changed() then return end
                    if legacy_ok and remote then
                        Life.nextTick(UIManager, function()
                            if not stop_if_changed() then WebDAV.confirm_jump(client, remote) end
                        end)
                    elseif legacy_err ~= "missing" then
                        show("墨桥：读取旧版远端记录失败 —— " .. WebDAV.describe_error(legacy_err))
                    else
                        -- 首次同步 TXT 往往只有 Moon+ 的 .po，不能因没有墨桥历史就提前返回。
                        Moonsync.peek_po(client, function(peek)
                            if stop_if_changed() then return end
                            if peek then
                                Moonsync.import_from_moon(client)
                            else
                                show("墨桥：没有找到这本书的历史记录。")
                            end
                        end)
                    end
                end)
                return
            end

            -- 顺带看一眼静读天下的 .po,作为附加项列在最后。
            -- 取不到**也照样列出来**(显示「静读天下：无数据»)——
            -- 一项凭空消失比"明确告诉你没有"更让人困惑。
            Moonsync.peek_po(client, function(peek)
                if stop_if_changed() then return end
                local extra = {
                    text = Moonsync.peek_label(peek, os.time(), peek and Moonsync.local_position(client, true)),
                    prepare_preview = peek and function(alive, done)
                        Moonsync.prepare_metrics(client.ui.document.file, function()
                            return alive() and not self._close_upload_started and target_unchanged()
                        end, function(err, scanned)
                            local label
                            if not err and scanned and alive() then
                                label = Moonsync.peek_label(peek, os.time(), Moonsync.local_position(client, true))
                            end
                            done(err, label)
                        end)
                    end or nil,
                    preview_entry = peek and function()
                        local location = Moonsync.position_from_po(client.ui.document.file, peek.po)
                        if not location then return end
                        return { text_anchor = location.snippet, anchor_skip = location.anchor_skip,
                            character_percent = location.character_percent,
                            require_unique_text = true, device_label = "静读天下", updated_at = peek.modified }
                    end or nil,
                    on_select = function()
                        if peek then
                            if stop_if_changed() then return end
                            Moonsync.import_from_moon(client)
                        else
                            -- 自动推的名字找不到时,十有八九是两边的书名不一致。
                            -- 直接让用户从目录里挑一份,比丢一句"没有"有用得多。
                            if stop_if_changed() then return end
                            Moonsync.pick_po(client, function(name)
                                if stop_if_changed() then return end
                                Moonsync.import_named(client, name)
                            end)
                        end
                    end,
                }
                WebDAV.choose_history(client, entries, function(item)
                    if stop_if_changed() then return end
                    WebDAV.download(client, item.url, function(download_ok, remote, remote_err)
                        if stop_if_changed() then return end
                        if not download_ok then
                            show("墨桥：下载失败 —— " .. WebDAV.describe_error(remote_err))
                            return
                        end
                        if not remote then
                            show("墨桥：没有找到这本书的远端阅读记录。")
                            return
                        end
                        if remote.book_id ~= entry.book_id then
                            show("墨桥：远端记录不属于当前书籍，已停止。")
                            return
                        end
                        if not self:_position_differs(entry, remote) then
                            show("墨桥：远端记录与当前位置相同。")
                            return
                        end
                        remote.server_modified = tonumber(item.modification)
                        Life.nextTick(UIManager, function()
                            if stop_if_changed() then return end
                            WebDAV.confirm_jump(client, remote, {
                                local_entry = entry,
                                on_upload = function()
                                    if stop_if_changed() then return end
                                    self:_with_network(function() self:_sync(entry, "upload") end, entry)
                                end,
                            })
                        end)
                    end)
                end, extra)
            end)
        end)
        return
    end

    -- 先合并同一阅读器里尚未返回的同位置上传，避免重复写盘、弹窗和派生进程。
    -- 比较实际位置，不使用每次采集都会变化的时间戳，也不吞掉翻页后的关书进度。
    local pending, count = self._pending_uploads or {}, 0
    for job in pairs(pending) do
        count = count + 1
        if job.book_id == entry.book_id and job.file == entry.book_file
                and job.device_id == self.device_id and job.page == entry.page
                and job.xpointer == entry.xpointer and job.percent == entry.percent
                and job.valid() then return end
    end
    -- 等待联网、下一帧派发时也限制暂存数量，与后台并发上限一致。
    if count >= 3 then show("墨桥：上传请求未发出：后台任务繁忙，请稍后重试。") return end
    -- 本机章节只写首页缓存，紧凑云端载荷仍由 State 白名单序列化。
    entry.home_chapter = require("inkbridge_home_history").captureChapter(self.ui, entry)
    local history_name = self:_history_name(entry)
    if not history_name then show("墨桥：无法生成安全的历史文件名，请检查设备标识。") return end
    local history_path = self:_staging_dir() .. "/" .. history_name
    -- 上传历史文件本身，避免每次上传覆盖同一个云端对象。
    local ok, err = State.write_file(history_path, entry)
    if not ok then show("墨桥：写入暂存文件失败 —— " .. tostring(err)); return end

    -- 历史记录是追加式文件，直接上传当前文件名即可。
    -- 只有 Cloud Storage 收到 provider 的 2xx 回调后才显示成功。
    local upload_started = os.time()
    local upload_progress = InfoMessage:new{ text = "墨桥：正在上传阅读进度…" }
    UIManager:show(upload_progress)
    local job = { book_id=entry.book_id, file=entry.book_file, device_id=self.device_id,
        page=entry.page, xpointer=entry.xpointer, percent=entry.percent, valid=target_unchanged }
    self._pending_uploads = pending
    pending[job] = true
    local function release()
        if not pending[job] then return false end
        Life.forget(release)
        pending[job] = nil
        os.remove(history_path)
        UIManager:close(upload_progress)
        return true
    end
    -- WebDAV provider 使用同步 HTTP；先让 KOReader 绘制提示，再进入上传调用。
    Life.watch(release)
    Life.nextTick(UIManager, function()
      if not target_unchanged() then
          release(); stop_if_changed(); return
      end
      client._create_history = true
      client._target_valid = target_unchanged
      local function complete(upload_ok, upload_err, status)
        if not release() or not Life.active(epoch) then return end
        local elapsed = math.max(0, os.time() - upload_started)
        local elapsed_text = elapsed < 60 and (elapsed .. " 秒")
            or (math.floor(elapsed / 60) .. " 分 " .. (elapsed % 60) .. " 秒")
        local elapsed_note = elapsed > 0 and ("，用时 " .. elapsed_text) or ""
        if upload_ok and not target_unchanged() then
            show("墨桥：进度已上传，目标已变化，后续操作已取消。")
        elseif upload_ok then
            require("inkbridge_home_history").observe(self, entry, "墨桥 · 本机上传",
                entry.book_file, entry.book_id)
            -- 顺手把进度写进静读天下的 .po:上传本身就是在声明"我这边是最新的",
            -- 静读天下因此能无感跟随,不必再多点一次按键。
            -- 整段用 pcall 包住:写回失败绝不能影响"上传成功"这个结论。
            local closing = options and options.close_document
            local finished = false
            local function report(note,preparation_error)
                if not Life.active(epoch) then return end
                -- 仅在首页上把普通成功通知作为原生 toast，避免吃掉下一次点击。
                -- 附加说明仍完整展示；失败、未确认等路径不使用此标记。
                local home = package.loaded.inkbridge_home
                local toast = not note and home and home.instance and UIManager.getTopmostVisibleWidget
                    and UIManager:getTopmostVisibleWidget() == home.instance
                UIManager:show(InfoMessage:new{
                    text = "墨桥：阅读进度上传成功" .. elapsed_note .. "。" .. (note and ("\n" .. note) or ""),
                    timeout = 4, inkbridge_upload_success = true, toast = toast,
                })
                -- 关书后延迟整理；统计中断时不启动。
                if not preparation_error and target_unchanged() and WebDAV.can_auto_prune(target_server) then
                    local function clean()
                        if target_unchanged() and NetworkMgr:isConnected() then
                            pcall(client._prune_history,client,entry.book_id,history_name)
                        end
                    end
                    if not closing then clean()
                    elseif UIManager.scheduleIn then UIManager:scheduleIn(1,clean) end
                end
            end
            local function finish_upload(preparation_error)
                if finished or not Life.active(epoch) then return end
                finished = true
                if not target_unchanged() then
                    report("WebDAV 目标已变化，静读天下写回与历史清理已跳过",true)
                elseif preparation_error then
                    report("静读天下未同步（" .. preparation_error .. "）",true)
                elseif closing or not Moonsync.auto_enabled() then report()
                elseif initial_doc and (self._close_upload_started or not self.ui or self.ui.document~=initial_doc) then
                    report("书籍已关闭或变化，静读天下写回已跳过。",true)
                else
                    Moonsync.push_after_upload(client,entry,report)
                end
            end
            if not closing and Moonsync.auto_enabled() and target_unchanged() then
                if not pcall(Moonsync.prepare_document, client, finish_upload, true) then
                    finish_upload("无法准备正文统计")
                end
            else
                finish_upload()
            end
        elseif status == "unconfirmed" or status == "not_started" then
            show("墨桥：" .. upload_err)
        else
            show("墨桥：阅读进度上传失败" .. elapsed_note .. " —— "
                .. WebDAV.describe_error(upload_err))
        end
      end
      local called, reason = pcall(WebDAV.upload, client, history_path, complete)
      if not called then
          if not pending[job] then error(reason) end
          complete(false, "上传结果未确认，请先核对云端记录。", "unconfirmed")
      end
    end)
end

-- ── 云端历史记录的保留策略 ────────────────────────────────────────────────
--
-- 只有确认服务端执行条件删除后才能启用以下策略。当前所有目标均仅追加。
--
--     每台设备、每本书,只保留最近 HISTORY_KEEP 条。
--
-- 仅整理已核对为本机的记录。一台设备留 N 条,
-- 三台设备就有 3N 条 —— 这才是"每台设备还能翻到自己的历史"该有的量。
-- 如果按书全局只留 N 条,一台很少同步的设备的历史会被另一台挤光。
--
-- 为什么按**服务器时间**排序:记录名里的时间戳是设备本地时钟,两台机器差几分钟
-- 很正常;列表项的 modification 来自同一台服务器,才是可比的(和"选更新"同一套理由)。
InkBridge.HISTORY_KEEP = 3

-- 删掉超出上限的旧记录;完成(或放弃)时回调删掉的条数。
--
-- 删除是**不可逆**的,每条安全线缺一不可:
--   1. list_history 的短哈希只产生候选,下载后还要核对完整 book_id;
--   2. 只有取得强 ETag 的记录才能参与删除,并以 If-Match 防止并发改写后误删;
--   3. **刚上传的那一条永不删**(按文件名精确排除),不依赖服务器时间戳;
--   4. **认不出设备名的记录一律不碰**(旧格式),避免误清另一台设备的历史;
--   5. 删除使用开始时 WebDAV 目标的快照,配置变化后停止后续请求;
--   6. 派发和回调均有异常/重复保护,且清理失败不改变已报告的上传成功。
function InkBridge:_prune_history(book_id, keep_name, on_done)
    local epoch = Life.epoch
    local owner = self._inkbridge_original_plugin or self
    local finished = false
    local function done(n)
        if finished then return end
        finished = true
        if on_done then pcall(on_done, n or 0) end
    end
    if not WebDAV.can_auto_prune(owner.server) then done(0); return end
    if type(book_id) ~= "string" or #book_id ~= 32 or book_id:find("[^%x]") then
        done(0)
        return
    end
    local device_id = self.device_id
    if type(device_id) ~= "string" or device_id == "" then done(0); return end
    if type(self.server) ~= "table" or self.server.type ~= "webdav" then done(0); return end
    local target_server = {}
    for key, value in pairs(self.server) do target_server[key] = value end
    local function target_unchanged()
        if not Life.active(epoch) or type(owner.server) ~= "table" or owner.device_id ~= device_id then return false end
        for key, value in pairs(target_server) do
            if owner.server[key] ~= value then return false end
        end
        for key in pairs(owner.server) do
            if target_server[key] == nil then return false end
        end
        return true
    end
    local client = setmetatable({ server = target_server, _target_valid = target_unchanged }, { __index = self })
    if type(WebDAV.delete_file) ~= "function" or type(WebDAV.download) ~= "function" then
        done(0)
        return
    end

    local ok_call, err = pcall(function()
        WebDAV.list_history(client, book_id:sub(1, 8), function(listed, entries)
            if finished then return end
            if not listed or type(entries) ~= "table" then done(0); return end

            -- 短哈希只用于找候选；逐条核对完整身份和强 ETag 后才允许参与清理。
            local candidates, candidate_index, visited = {}, 0, {}
            local folder = (target_server.url or ""):gsub("^/+", ""):gsub("/+$", "")
            if folder ~= "" then folder = folder .. "/" end
            for _, item in ipairs(entries) do
                local device, source = self:_record_device(item.text)
                local path = device and (folder .. item.text)
                if device and device ~= "" and (not source or source == hex(device_id))
                        and not item.text:find("/",1,true) and WebDAV._is_safe_remote_path(item.url)
                        and (item.url == path or item.url == "/" .. path) and not visited[path] then
                    visited[path] = true
                    candidates[#candidates + 1] = { item = item, source = source }
                end
            end
            if #candidates <= InkBridge.HISTORY_KEEP then done(0); return end
            -- 先核验新格式，再兼顾旧记录。单轮限制请求数，避免积压历史长期占用网络。
            table.sort(candidates,function(a,b)
                if (not a.source) ~= (not b.source) then return a.source ~= nil end
                return (tonumber(a.item.modification) or 0) > (tonumber(b.item.modification) or 0)
            end)
            local verified = {}
            local function later(fn)
                if UIManager.scheduleIn then UIManager:scheduleIn(0.05,fn) else UIManager:nextTick(fn) end
            end
            local function plan_deletions()
                local doomed = {}
                table.sort(verified, function(a, b)
                    if a.item.text == keep_name then return b.item.text ~= keep_name end
                    if b.item.text == keep_name then return false end
                    local ta,tb=tonumber(a.item.modification) or 0,tonumber(b.item.modification) or 0
                    if ta==tb then return a.item.text>b.item.text end
                    return ta>tb
                end)
                for i = InkBridge.HISTORY_KEEP + 1, #verified do
                    if verified[i].item.text ~= keep_name then doomed[#doomed + 1] = verified[i] end
                end
                if #doomed == 0 then done(0); return end

                -- 已验证目标也要逐条检查条件删除能力和配置。
                local index, deleted = 0, 0
                local function step()
                    if finished then return end
                    if not target_unchanged() or not WebDAV.can_auto_prune(target_server) then done(deleted); return end
                    index = index + 1
                    local target = doomed[index]
                    if not target then done(deleted); return end
                    local callback_called = false
                    local function on_deleted(ok_one)
                        if callback_called or finished then return end
                        callback_called = true
                        if ok_one then deleted = deleted + 1 end
                        later(step)
                    end
                    local called, call_err = pcall(WebDAV.delete_file, client, target.item.url,
                        on_deleted, target.etag)
                    if not called then
                        pcall(function()
                            require("logger").warn("InkBridge history cleanup delete failed",
                                tostring(call_err):match("^[^\n]*:%d+:") or "unknown source")
                        end)
                        on_deleted(false)
                    end
                end
                later(step)
            end

            local function verify_next()
                candidate_index = candidate_index + 1
                local candidate = candidates[candidate_index]
                if not candidate or candidate_index > 16 then plan_deletions(); return end
                local callback_called = false
                local function on_download(ok, remote, _, etag)
                    if callback_called or finished then return end
                    callback_called = true
                    if not target_unchanged() then done(0); return end
                    local valid_remote_id = type(remote) == "table"
                        and type(remote.book_id) == "string" and #remote.book_id == 32
                        and not remote.book_id:find("[^%x]")
                    if not ok or not valid_remote_id then
                        done(0)
                        return
                    end
                    if candidate.source and remote.device_id ~= device_id then done(0); return end
                    if remote.book_id == book_id and remote.device_id == device_id then
                        if not WebDAV.strong_etag(etag) then
                            done(0)
                            return
                        end
                        verified[#verified + 1] = { item = candidate.item, etag = etag }
                    end
                    later(verify_next)
                end
                if finished then return end
                if not target_unchanged() then done(0); return end
                local called, call_err = pcall(WebDAV.download, client, candidate.item.url, on_download)
                if not called then
                    pcall(function()
                        require("logger").warn("InkBridge history cleanup verification failed",
                            tostring(call_err):match("^[^\n]*:%d+:") or "unknown source")
                    end)
                    on_download(false)
                end
            end
            later(verify_next)
        end)
    end)

    if not ok_call then
        -- 连列目录都没派出去:什么都别做(记录留着总比删错好)
        done(0)
    end
end

-- 比较两个位置，而不是比较跨设备的 Unix 时间。
-- 不同设备的系统时钟可能相差几分钟，手动下载时仍应让用户看到远端位置。
function InkBridge:_position_differs(left, right)
    if left.xpointer and right.xpointer then return left.xpointer ~= right.xpointer end
    if left.page and right.page then return tonumber(left.page) ~= tonumber(right.page) end
    return math.abs((tonumber(left.percent) or 0) - (tonumber(right.percent) or 0)) > 0.0001
end

-- 所有同步动作都先确认网络，再执行。
--
-- 为什么需要这一步：WebDAV provider 的 run() 内部是
-- NetworkMgr:willRerunWhenConnected()——未联网时它**直接返回且不执行回调**，
-- 只是把动作登记到“联网后重跑”。于是用户点菜单后既没有成功提示也没有失败提示，
-- 看起来就像插件坏了。这里用 promptWifiOn 明确征询用户并等待连接，
-- 连接失败则给出可见的取消提示，从根上消除“静默无反应”。
function InkBridge:_with_network(action, entry)
    local epoch = Life.epoch
    if not Life.active(epoch) then return end
    if NetworkMgr:isConnected() then
        action()
        return
    end
    local pending = true
    local original, target_unchanged
    if entry then
        -- 等待 Wi-Fi 时不让回调持有已关闭的大文档。
        original = setmetatable({ self.ui.document }, { __mode = "v" })
        target_unchanged = select(2, capture_target(self))
    end
    NetworkMgr:promptWifiOn(function()
        if not pending or not Life.active(epoch) then return end
        pending = false
        if not NetworkMgr:isConnected() then
            show("墨桥：未连接网络，操作已取消。")
            return
        end
        if entry then
            if not target_unchanged() then
                show("墨桥：WebDAV 目标已变化，已取消本次同步。")
                return
            end
            if not self.ui or not self.ui.document or self.ui.document ~= original[1]
                    or State.book_id(entry.book_file, self.ui) ~= entry.book_id then
                show("墨桥：等待联网时书籍已关闭或变化，已取消本次同步。")
                return
            end
        end
        action()
    end)
end

-- 菜单动作：读取当前页并发起同步。
function InkBridge:upload_current()
    local entry, err = self:_book_context()
    if not entry then show("墨桥：" .. WebDAV.describe_error(err)); return end
    self:_with_network(function() self:_sync(entry, "upload") end, entry)
end

-- CloseDocument 在文档释放前派发；必须同步采集，不能 nextTick 后访问已关闭文档。
-- 自动关书只追加墨桥记录，不顺带写 Moon+，也不注册联网后的延迟重跑。
function InkBridge:onCloseDocument()
    stopMobile()
    if self._close_upload_started then return end
    self._close_upload_started = true
    if not Life.active() then return end
    if type(self.server) ~= "table" or self.server.type ~= "webdav" then return end
    if not NetworkMgr:isConnected() then
        show("墨桥：当前离线，本次关书进度未上传云端。")
        return
    end
    local ok, err = pcall(function()
        local entry, context_err = self:_book_context()
        if not entry then
            show("墨桥：关书进度未上传 —— " .. WebDAV.describe_error(context_err or "无法读取关书位置"))
            return
        end
        self:_sync(entry, "upload", { close_document = true })
    end)
    if not ok then show("墨桥：关书进度未上传 —— " .. tostring(err)) end
    -- 不返回 true，避免消费事件后阻止其他模块保存、关闭文档。
end

-- 菜单动作：读取当前页并发起同步。
-- 如果远端记录更新，会在同步回调后显示跳转确认框。
function InkBridge:download_current()
    local entry, err = self:_book_context()
    if not entry then show("墨桥：" .. WebDAV.describe_error(err)); return end
    self:_with_network(function() self:_sync(entry, "download") end, entry)
end

-- 是否已经配置过云同步目标(决定一级菜单要不要放"未配置"引导)。
function InkBridge:_has_server()
    local s = G_reader_settings and G_reader_settings:readSetting("inkbridge_webdav_server")
    return type(s) == "table" and s.type ~= nil
end

-- 状态页不需要书籍哈希或设备身份：它们只在实际同步时才有用。避开 _book_context()
-- 既避免一次可能较慢的 partialMD5，也确保这个只读入口不会创建同步上下文。
function InkBridge:_status_book_context()
    return State.read_position(self.ui)
end

-- 轻量同步状态页只读取现有状态：不联网、不写设置，也不触发上传或下载。
-- 入口放在一级菜单，用户在同步前能先确认目标、当前书和兼容平台有没有配对。
function InkBridge:_sync_status_rows()
    local rows = {}
    local server = self.server
    if type(server) == "table" and server.type == "webdav" then
        rows[#rows + 1] = { "云端目标", display_webdav_target(server) }
        rows[#rows + 1] = { "墨桥目录", tostring(server.url or "/") }
    else
        rows[#rows + 1] = { "云端目标", "尚未设置" }
    end

    local ip, reason = IPv6.status()
    rows[#rows + 1] = { "本机 IPv6", ip or reason }
    local entry = self:_status_book_context()
    if entry then
        rows[#rows + 1] = { "当前书籍", tostring(entry.book_name or "未知书名") }
        local percent = tonumber(entry.percent)
        local position = percent and string.format("%.2f%%", percent * 100) or "无法读取"
        if entry.page and entry.total_pages then
            position = position .. string.format("（第 %s / %s 页）", tostring(entry.page), tostring(entry.total_pages))
        end
        rows[#rows + 1] = { "本地位置", position }
    else
        rows[#rows + 1] = { "当前书籍", "未打开可同步书籍" }
    end

    local platform = Moonsync.get_platform()
    rows[#rows + 1] = { "兼容平台", tostring(platform.name or "未设置") }
    rows[#rows + 1] = { "平台目录", Moonsync.get_dir() }
    return rows
end

function InkBridge:show_sync_status()
    local rows = self:_sync_status_rows()
    local title = Meta.inkbridge_title .. " · 同步状态"
    local ok, KeyValuePage = pcall(Material.widget, "keyvaluepage")
    if ok and type(KeyValuePage) == "table" and type(KeyValuePage.new) == "function" then
        UIManager:show(KeyValuePage:new{
            title = title,
            kv_pairs = rows,
        })
        return
    end

    -- 极老 KOReader 没有 KeyValuePage 时保留可读的纯文本退路。
    local lines = { title }
    for _, row in ipairs(rows) do
        lines[#lines + 1] = tostring(row[1]) .. "：" .. tostring(row[2])
    end
    show(table.concat(lines, "\n"))
end

-- 一个云同步后端内部:它自己的连接设置 + 借它同步的各个阅读器目录。
-- 注意:「墨桥同步目录」是**整个**选服务器+选目录;只有一台服务器时,
-- KOReader 的云存储列表里本来就只有一项,用户点一下也就进目录了(见 README 说明)。
function InkBridge:_webdav_menu()
    local plat = Moonsync.get_platform()
    local usable = plat.status == "ok"
    return {
        { text = "墨桥同步目录",
          help_text = "墨桥进度存放的目录（配了多台服务器时先选服务器）",
          callback = function() WebDAV.pick_server(self) end },
        -- 兼容平台放在目录上面:它决定了下面那个目录是"哪一家"的。
        { text = "兼容平台",
          help_text = "当前：" .. plat.name,
          sub_item_table_func = function() return self:_platform_menu() end },
        { text = (plat.short or plat.name) .. "同步目录",
          help_text = usable
              and "用 KOReader 的云浏览器选：点进目录，**长按**要用的那一层再确认"
              or Moonsync.platform_reason(plat, false),
          enabled_func = function() return usable end,
          callback = function() self:set_moon_dir() end },
        -- 手动选文件不是"高级功能",而是自动认不出时的**唯一出路**,
        -- 所以和目录摆在一起,不藏进高级选项。
        { text = "手动选择进度文件",
          help_text = "自动找不到时从目录里挑一份（只读文件名，不耗下载额度）",
          enabled_func = function() return usable end,
          callback = function()
              Moonsync.pick_po(self, function(name) Moonsync.import_named(self, name) end)
           end },
        { text = "TXT 坐标设置",
          help_text = "须与 Moon+ 的设备类型和段落缩进一致；仅支持中文模式，关闭删除多余空行、姓名替换与繁简转换。",
          enabled_func = function() return usable end,
          sub_item_table_func = function()
              local items = {}
              for _, profile in ipairs(Moonsync.TXT_PROFILES) do
                  items[#items + 1] = {
                      text = profile.name,
                      checked_func = function()
                          local current = Moonsync.get_txt_profile()
                          return current and current.id == profile.id or false
                      end,
                      callback = function()
                          Moonsync.set_txt_profile(profile.id)
                          show("TXT 坐标：" .. profile.name .. "。请确认 Moon+ 使用中文模式，关闭删除多余空行、姓名替换与繁简转换。")
                      end,
                  }
              end
              return items
          end },
    }
end

-- 兼容平台。
--
-- 目前只有静读天下真正可用。另外两家**刻意也列出来**,但原因不同:
--   * 藏起来会让人以为这个插件只打算支持一家,而"从另一台设备的阅读器里捞进度"
--     这件事本身是通用的,只差一份格式样本;
--   * 开源阅读:只差一份样本 → 「格式待破译」;
--   * Readest:格式**已经破译完了**,是那条通道读不懂 KOReader 的位置
--     → 「不建议接」,并告诉用户该走官方通道。
-- 点它们**都不会**让插件去猜别人的格式 —— 猜错的表现是"跳到书里随便一个位置",
-- 比直接说"还不行"危险得多,所以只给一句说明。
--
-- 三种状态的标签与说明文字全部来自 Moonsync.platform_label / platform_reason,
-- 这里不再自己拼字符串(见 moonsync 里那段注释)。
function InkBridge:_platform_menu()
    local items = {}
    for _, p in ipairs(Moonsync.PLATFORMS) do
        items[#items + 1] = {
            text = Moonsync.platform_label(p),
            help_text = p.note,
            checked_func = function() return Moonsync.get_platform().id == p.id end,
            callback = function()
                if p.status ~= "ok" then
                    show(Moonsync.platform_reason(p, true))
                    return
                end
                Moonsync.set_platform(p.id)
                show("墨桥：兼容平台已切换为 " .. p.name .. "。")
            end,
        }
    end
    return items
end

-- 首页与阅读菜单共用同一组入口，打开时读取最新开关状态。
function InkBridge:_display_menu()
    local items = ReadingSkin.menu(self)
    table.insert(items, 1,
        { text = "彩屏设备", setting_text = "彩屏设备", help_text = "手动勾选后显示墨桥正文配色。默认不勾选，按墨水屏使用。",
          text_func = function() return (ReadingSkin.isColorDevice() and "✓ " or "▢ ") .. "彩屏设备" end,
          checked_func = ReadingSkin.isColorDevice,
          callback = function(touchmenu_instance)
              ReadingSkin.setColorDevice(not ReadingSkin.isColorDevice(), self.ui)
              if touchmenu_instance then touchmenu_instance:updateItems() end
          end })
    items[#items + 1] = { text = "锁屏数据看板", icon = "appbar.pageview",
        sub_item_table_func = function()
            dashboard = require("inkbridge_dashboard")
            return dashboard.menu(self)
        end }
    return items
end

function InkBridge:ipv6_settings()
    local ip, reason, config = IPv6.status()
    local enabled = G_reader_settings:readSetting(IPv6.setting) == true
    local status = "本机 IPv6\n" .. (ip or reason)
    if not enabled and not config then
        UIManager:show(InfoMessage:new{ text = status })
        return
    end
    UIManager:show(ConfirmBox:new{
        text = status .. "\n\n" .. (enabled and
            "停止在联网和唤醒时启用 IPv6？当前网络设置保持不变。" or
            "允许墨桥现在及以后联网、唤醒时启用 Kindle 的 Wi-Fi IPv6 自动配置？这会影响整台设备，已有服务可能通过 IPv6 可达。仅在可信网络使用。"),
        ok_text = enabled and "停止自动启用" or "允许自动启用", cancel_text = "取消",
        ok_callback = function()
            if enabled then
                IPv6.cancel()
                G_reader_settings:delSetting(IPv6.setting)
            else
                G_reader_settings:saveSetting(IPv6.setting, true)
                local message, success = IPv6.reconnect()
                if success == false then G_reader_settings:delSetting(IPv6.setting) end
                show(message or "请先连接 Wi-Fi。")
            end
        end,
    })
end

function InkBridge:web_admin(refresh)
    require("inkbridge_mobile").open(self, refresh)
end

function InkBridge:_sync_menu()
    local items = self:_webdav_menu()
    local options = {
        { text = "修改设备名称（当前：" .. tostring(self.device_label or "KOReader") .. "）", short_text = "设备名称", icon = "edit",
          help_text = "默认自动读设备型号；两台设备同名会导致记录被当成同一台",
          callback = function() self:set_device_label() end },
        { text = "打开书时自动核对云端更新", setting_text = "开书时核对云端进度", icon = "cre.render.reload",
          help_text = "只在你已经联网时检查；不会自己开 Wi-Fi",
          checked_func = function() return self:auto_check_enabled() end,
          callback = function()
              self:set_auto_check(not self:auto_check_enabled())
              show("墨桥：打开书时自动核对已"
                  .. (self:auto_check_enabled() and "开启。" or "关闭。"))
          end },
        -- 写回不在菜单里放"按钮":上传进度时会自动写(见 _sync 的成功回调)。
        -- 这里只留一个开关,因为它是**覆盖另一台设备状态**的动作。
        { text = "上传时自动写入静读天下", setting_text = "上传时写回静读天下", icon = "move.up",
          checked_func = function() return Moonsync.auto_enabled() end,
          callback = function()
              Moonsync.set_auto(not Moonsync.auto_enabled())
              show("墨桥：上传时自动写入静读天下已"
                  .. (Moonsync.auto_enabled() and "开启。" or "关闭。"))
          end },
    }
    for _, item in ipairs(options) do items[#items + 1] = item end
    items[#items+1] = { text = "IPv6 自动配置", icon = "wifi",
        help_text = "查看本机 IPv6 地址或授权 Kindle 自动配置 Wi-Fi",
        callback = function() self:ipv6_settings() end }
    return items
end

function InkBridge:_about_menu(settings_only)
    local items = {
        { text = "检查更新 · v" .. tostring(Meta.version or "unknown"), icon = "cre.render.reload",
         help_text = "点击可检查更新",
          callback = function() self:check_update() end },
       -- 下面两条是纯展示项(故意不带 callback):墨水屏性能差,
       -- 打开浏览器不现实,把链接摆出来让用户抄写更实际。
        { text = "GitHub 更新" },
       { text = Update.HOMEPAGE, setting_text = "项目主页", help_text = "项目主页（不联网打开）" },
       { text = "许可证 GPL-3.0" },
       { text = Meta.fullname, setting_text = "版本说明" },
    }
    if settings_only then table.remove(items, 1) end
    return items
end

-- 检查更新。发现新版后必须由用户确认，下载、校验和替换成功后再提示重启。
function InkBridge:check_update()
    self:_with_network(function()
        show("墨桥：正在检查更新…")
        if UIManager.forceRePaint then UIManager:forceRePaint() end
        Life.nextTick(UIManager, function() self:_do_check_update() end)
    end)
end

function InkBridge:_do_check_update()
    local source_name = "GitHub"
    local ok_http, http   = pcall(require, "socket.http")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    if not (ok_http and ok_ltn12) then
        show("墨桥：本机缺少网络模块，无法检查更新。")
        return
    end

    -- 必须持有接收表；ltn12 内部临时创建的表不会自动赋回 sink。
    local sink, code, request_error, received = {}, nil, nil, 0
    local ok_timeout, timeout = pcall(require, "socketutil")
    if ok_timeout then timeout:set_timeout(timeout.FILE_BLOCK_TIMEOUT, timeout.FILE_TOTAL_TIMEOUT) end
    local ok, err = pcall(function()
        local result, status = http.request{
            url    = Update.API_URL,
            method = "GET",
            redirect = true,
            sink = function(chunk, sink_err)
                if sink_err then return nil, sink_err end
                if chunk then
                    received = received + #chunk
                    if received > 65536 then return nil, "版本说明超过64KB" end
                    sink[#sink + 1] = chunk
                end
                return 1
            end,
            headers = {
                -- GitHub 的 API 不带 User-Agent 会直接 403
                ["User-Agent"] = "inkbridge-koplugin",
                ["Accept"]     = "application/vnd.github+json",
            },
        }
        -- request 还会返回 headers/status；先接住状态码，避免把 headers
        -- 透传成 tonumber 的进制参数，导致 HTTP 200 也被误报成连接失败。
        code = tonumber(status)
        if not result or not code then code = nil; request_error = status or result or "未返回 HTTP 状态码" end
    end)
    if ok_timeout then timeout:reset_timeout() end
    local body = type(sink) == "table" and table.concat(sink) or ""

    if not ok or not code then
        show("墨桥：" .. source_name .. " 更新请求失败（" .. tostring(ok and request_error or err)
            .. "）。\n项目主页：" .. Update.HOMEPAGE)
        return
    end
    if code ~= 200 then
        show(string.format("墨桥：%s 返回 %d，检查更新失败。", source_name, code))
        return
    end

    local ok_json, rapidjson = pcall(require, "rapidjson")
    local decode = (ok_json and rapidjson and rapidjson.decode) or nil
    local rel, err
    rel, err = Update.parse_release(body, decode)
    if not rel then
        show("墨桥：没能读懂 " .. source_name .. " 的返回（" .. tostring(err) .. "）。\n项目主页："
            .. Update.HOMEPAGE)
        return
    end

    if Update.compare_versions((rel.tag:gsub("^v", "")), Meta.version or "?") > 0 then
        self:_confirm_install_update(rel)
        return
    end

    local kv = Update.describe(tostring(Meta.version or "?"), rel)
    local title = Meta.inkbridge_title .. " · 检查更新"
    local ok_kv, KeyValuePage = pcall(Material.widget, "keyvaluepage")
    if ok_kv and type(KeyValuePage) == "table" and KeyValuePage.new then
        UIManager:show(KeyValuePage:new{ title = title, kv_pairs = kv })
        return
    end
    -- 拿不到 KeyValuePage(极老版本)就退化成纯文本,不能让功能消失
    local lines = {}
    for _, row in ipairs(kv) do
        lines[#lines + 1] = tostring(row[1]) .. "：" .. tostring(row[2])
    end
    show(title .. "\n" .. table.concat(lines, "\n"))
end

local function plugin_directory()
    local source = debug.getinfo(1, "S").source or ""
    source = source:sub(1, 1) == "@" and source:sub(2) or source
    return source:match("^(.*)[/\\][^/\\]+$")
end

function InkBridge:_install_update(rel)
    if type(rel) ~= "table" or type(rel.asset_url) ~= "string"
            or type(rel.asset_name) ~= "string" then
        return false, "GitHub 发布没有可下载的 ZIP 安装包"
    end
    local digest = Update.sha256_digest(rel.asset_digest)
    if not digest then
        return false, "GitHub 发布没有可验证的 SHA-256，已拒绝安装"
    end
    local release_prefix = "https://github.com/" .. Update.REPO .. "/releases/download/"
    if rel.asset_url:sub(1, #release_prefix) ~= release_prefix then
        return false, "更新下载地址不是官方 GitHub Release 地址"
    end
    if rel.asset_name ~= "inkbridge.moon.koplugin-" .. rel.tag .. ".zip"
            or (tonumber(rel.asset_size) or 0) <= 0 or tonumber(rel.asset_size) % 1 ~= 0
            or tonumber(rel.asset_size) > 20 * 1024 * 1024 then
        return false, "更新包名称或大小不符合预期"
    end
    local ok_util, util = pcall(require, "util")
    local ok_ds, data_storage = pcall(require, "datastorage")
    local ok_http, http = pcall(require, "socket.http")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    if not (ok_util and ok_ds and ok_http and ok_ltn12) then
        return false, "本机缺少自动更新所需模块"
    end

    local root = data_storage:getDataDir() .. "/inkbridge-update"
    local archive = root .. "/" .. rel.asset_name:gsub("[^%w%._%-]", "_")
    util.makePath(root)
    local file = io.open(archive, "wb")
    if not file then return false, "无法创建更新下载文件" end
    local ok_sockutil, socketutil = pcall(require, "socketutil")
    if ok_sockutil then socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT) end
    local downloaded, limit = 0, tonumber(rel.asset_size)
    local sink = function(chunk, sink_err)
        if sink_err then return nil, sink_err end
        if chunk then
            downloaded = downloaded + #chunk
            if downloaded > 20 * 1024 * 1024 or (limit and downloaded > limit) then
                return nil, "更新包超过声明大小限制"
            end
            local wrote, write_err = file:write(chunk)
            if not wrote then return nil, write_err end
        end
        return 1
    end
    local request_ok, result, status = pcall(function()
        local transport_result, http_code = http.request{
            url = rel.asset_url,
            method = "GET",
            redirect = true,
            sink = sink,
            headers = {
                ["User-Agent"] = "inkbridge-koplugin",
                ["Accept"] = "application/octet-stream",
            },
        }
        return transport_result, http_code
    end)
    -- 下载文件由本层统一关闭；网络库可能多次结束 sink 或在结束后报错。
    local closed, close_err = file:close()
    if ok_sockutil then socketutil:reset_timeout() end
    if not request_ok then
        os.remove(archive)
        return false, "下载更新包失败：" .. tostring(result)
    end
    if not result or tonumber(status) ~= 200 then
        os.remove(archive)
        return false, "下载更新包失败：HTTP " .. tostring(status or result)
    end
    if not closed then
        os.remove(archive)
        return false, "无法保存更新包：" .. tostring(close_err)
    end
    if downloaded ~= limit then
        os.remove(archive)
        return false, "下载文件大小与更新说明不一致"
    end

    local Installer = require("inkbridge_update_install")
    local installed, err = Installer.install(archive, plugin_directory(), digest,
        rel.tag, { digest_matches = Update.digest_matches })
    if not installed then return false, err end
    return true
end

function InkBridge:_confirm_install_update(rel)
    UIManager:show(ConfirmBox:new{
        text = "发现新版本 " .. tostring(rel.tag)
            .. (rel.notes and ("\n" .. rel.notes) or "")
            .. "。将下载并替换墨桥插件，完成后需要重启 KOReader。\n\n继续吗？",
        ok_text = "下载并安装",
        cancel_text = "取消",
        ok_callback = function()
            show("墨桥：正在下载更新…")
            Life.nextTick(UIManager, function()
                -- 模块加载、解压等异常也必须转成提示，不能退出 KOReader 的 UI 循环。
                local safe, ok, err = pcall(self._install_update, self, rel)
                if not safe then ok, err = false, ok end
                if not ok then
                    show("墨桥：更新失败。\n" .. tostring(err))
                    return
                end
                UIManager:show(ConfirmBox:new{
                    text = "墨桥已更新到 " .. tostring(rel.tag) .. "。请重启 KOReader 使新版本生效。",
                    ok_text = "立即重启",
                    cancel_text = "稍后重启",
                    ok_callback = function()
                        -- 走原生菜单的关书和保存路径，直接 quit(85) 会跳过 Restart 广播。
                        if UIManager.broadcastEvent and UIManager.restartKOReader then
                            UIManager:broadcastEvent(require("ui/event"):new("Restart"))
                            return
                        end
                        self:onRestart()
                        if UIManager.restartKOReader then UIManager:restartKOReader()
                        else UIManager:quit() end
                    end,
                })
            end)
        end,
    })
end

-- ── 打开书时自动核对云端有没有更新的进度 ──────────────────────────────────
--
-- 写法跟着 KOReader 官方进度同步插件(kosync)走:onReaderReady + nextTick + 一个开关。
-- 三条自我约束 —— 否则这功能会从"贴心"变成"骚扰":
--   1. **绝不自动开 WiFi**:只在已经联网时查,没网就静默跳过;
--   2. **本机没同步过的设备不提示**:否则第一次打开这本书就弹;
--   3. 同一本书 10 分钟内只查一次,免得反复翻书时狂发请求。
--
-- 新旧一律用**服务器时间**比:记录项的 modification 与 .po 的 Last-Modified
-- 都来自同一台服务器,不受两台设备时钟差的影响(设备本地时间不可比,这点吃过亏)。

InkBridge.AUTO_CHECK_SETTING  = "inkbridge_auto_check"
InkBridge.AUTO_CHECK_INTERVAL = 600      -- 同一本书两次检查的最小间隔(秒)

-- 每次开书都会新建插件实例。记录留在本次 KOReader 进程内，不持有文档、实例或密码。
local recent_checks = {}
local function begin_auto_check(server, book_id)
    local time = require("ui/time")
    local now = time.boottime_or_monotonic()
    local dir = Moonsync.get_dir()
    for i = #recent_checks, 1, -1 do
        local last = recent_checks[i]
        if now < last.at or now - last.at >= time.s(InkBridge.AUTO_CHECK_INTERVAL) then
            table.remove(recent_checks, i)
        elseif last.id == book_id and last.address == server.address and last.username == server.username
                and last.url == server.url and last.dir == dir then
            return false
        end
    end
    if #recent_checks >= 64 then table.remove(recent_checks, 1) end
    recent_checks[#recent_checks + 1] = { id = book_id, address = server.address, username = server.username,
        url = server.url, dir = dir, at = now }
    return true
end

function InkBridge:auto_check_enabled()
    local v = G_reader_settings:readSetting(InkBridge.AUTO_CHECK_SETTING)
    if v == nil then return true end     -- 默认开
    return v and true or false
end

function InkBridge:set_auto_check(on)
    G_reader_settings:saveSetting(InkBridge.AUTO_CHECK_SETTING, on and true or false)
end

-- 记录名格式:<书名>-MMDD-HHMMSS-<设备名>.<短哈希>.InkBridge.txt
-- 里面的时间戳与设备名只给人看;真正用来比新旧的是服务器时间。
function InkBridge:_record_device(name)
    if type(name) ~= "string" then return end
    local id, tag, label = name:match("^.*%-%d%d%d%d%-%d%d%d%d%d%d%-IB(%x+)_(%x+)%-(.-)%.%x+%.InkBridge%.txt$")
    if id and #tag == 20 then return label, id end
    return name:match("^.*%-%d%d%d%d%-%d%d%d%d%d%d%-(.-)%.%x+%.InkBridge%.txt$")
end

function InkBridge:_get_seen(book_id)
    local raw = G_reader_settings:readSetting("inkbridge_seen:" .. tostring(book_id))
    return type(raw) == "table" and raw or {}
end

function InkBridge:_set_seen(book_id, seen)
    G_reader_settings:saveSetting("inkbridge_seen:" .. tostring(book_id), seen or {})
end

-- KOReader 在书准备好之后会调用插件的这个方法(官方 kosync 插件同款)。
function InkBridge:onReaderReady()
    self._close_upload_started = nil
    State.bind_document(self.ui)
    if not self:auto_check_enabled() then return end
    local doc = self.ui and self.ui.document
    Life.nextTick(UIManager, function()
        if not self._close_upload_started and self.ui and self.ui.document == doc then self:_auto_check_remote() end
    end)
end

function InkBridge:_auto_check_remote()
    if not Life.active() or self._close_upload_started then return end
    if type(self.server) ~= "table" or self.server.type ~= "webdav" then return end

    -- **不自动开 WiFi**:没联网就安静跳过,把"要不要联网"留给用户决定
    if not NetworkMgr:isConnected() then return end

    local entry = self:_book_context()
    if not entry then return end        -- 没有书 / 取不到上下文:静默

    if not begin_auto_check(self.server, entry.book_id) then return end

    -- ★ 两条路**互相独立**。之前把 _auto_check_moon 放在 list_history 的回调里,
    -- 于是"这本书没有 KO 云端记录"时回调直接 return,静读天下那条**永远不执行** ——
    -- 真机上就表现为"打开书毫无反应"。KO 记录为空/失败,绝不能挡住另一条路。
    local server, unchanged = capture_target(self)
    local doc = self.ui and self.ui.document
    local function valid()
        return unchanged() and not self._close_upload_started and (self.ui and self.ui.document) == doc
    end
    local client = setmetatable({ server = server, _target_valid = valid, _inkbridge_original_plugin = self }, { __index = self })
    self:_auto_check_moon(entry, client)
    if not valid() then return end
    WebDAV.list_history(client, self:_history_prefix(entry), function(ok, records)
        if not valid() then return end
        if not ok or type(records) ~= "table" or #records == 0 then return end

        -- 同一台设备只留它最新的一条
        local newest = {}
        for _, item in ipairs(records) do
            local device, id = self:_record_device(item.text)
            local source = id and ("id:" .. id) or device
            local own = id and id == hex(self.device_id) or not id and device == self.device_label
            local t = tonumber(item.modification)
            if device and not own and t and (not newest[source] or t > newest[source].time) then
                newest[source] = { source = source, label = device, id = id, time = t, url = item.url }
            end
        end
        local cands = {}
        for _, c in pairs(newest) do cands[#cands + 1] = c end

        local seen = self:_get_seen(entry.book_id)
        local updates = WebDAV.select_updates(cands, seen)
        -- 首次看到各设备只建立服务器时间基线；不能一直跳过而永远无法提示。
        local initialized = false
        for _, candidate in ipairs(cands) do
            if not tonumber(seen[candidate.source]) then
                seen[candidate.source] = candidate.time
                if candidate.id then seen["url:"..candidate.source]=candidate.url end
                initialized = true
            end
        end
        if initialized then self:_set_seen(entry.book_id, seen) end
        if #updates == 0 then return end
        self:_ask_remote_update(entry, updates)
    end)
end

-- 静读天下那份单独查:它没有记录项,而且 .po 里没有时间戳。
-- 所以用**内容指纹** `(*章节, #偏移)` 当版本号 —— 内容变了就说明对面动过。
--
-- 防误报只有一条:远端位置与本机几乎相同时,多半正是"我们自己刚写出去的那次",
-- 不打扰。除此之外**第一次见到就提示** —— 否则刚装上这一版时,
-- 你在手机上改了位置、打开 KO 却没有任何反应,会以为功能坏了。
function InkBridge:_auto_check_moon(entry, client)
    local valid = client._target_valid
    Moonsync.peek_po(client, function(peek)
        if not valid() then return end
        if not peek or type(peek.po) ~= "table" then return end

        local key = "inkbridge_moon_fp:" .. tostring(entry.book_id)
        local fp  = tostring(peek.po.star) .. "#" .. tostring(peek.po.hash)
        if G_reader_settings:readSetting(key) == fp then return end   -- 没变过

        Moonsync.prepare_document(self, function(err)
            if err or not valid() or self._close_upload_started then return end
            local doc = self.ui and self.ui.document
            if not doc or State.book_id(doc.file, self.ui) ~= entry.book_id then return end
            self:_offer_moon_update(entry, peek, key, fp)
        end)
    end)
end

function InkBridge:_offer_moon_update(entry, peek, key, fp)
    local pos = Moonsync.local_position(self)
    -- 算不出本机偏移时仍给出提示；不把未知位置误判为章首。
    local same_place = pos and tonumber(pos.hash)
        and pos.section == tonumber(peek.po.star)
        and math.abs((tonumber(pos.hash) or 0) - (tonumber(peek.po.hash) or 0)) < 200
    local _, valid = capture_target(self)
    local function remember() if valid() then G_reader_settings:saveSetting(key,fp) end end
    if same_place then remember(); return end

    UIManager:show(ConfirmBox:new{
        -- 只判断位置有没有变化。静读天下回翻旧章节时同样会触发。
        text = "静读天下那边有变化：\n"
            .. Moonsync.peek_label(peek, os.time(), pos) .. "\n\n要跳过去吗？",
        ok_text = "跳转",
        cancel_text = "忽略",
        cancel_callback = remember,
        ok_callback = function()
            if not valid() then return end
            Moonsync.import_from_moon(self, {
                already_confirmed = true,
                expected_book_id = entry.book_id,
                on_applied = remember,
            })
        end,
    })
end

function InkBridge:_ask_remote_update(entry, updates)
    local parts = {}
    for _, u in ipairs(updates) do
        parts[#parts + 1] = string.format("%s（%s）", u.label or u.source,
            WebDAV.human_age(os.time() - (WebDAV.correct_provider_time(u.time) or 0)))
    end
    local newest = updates[1]

    local _, unchanged = capture_target(self)
    local document = self.ui and self.ui.document
    local function remember()
        if not unchanged() then return end
        local seen = self:_get_seen(entry.book_id)
        for _, u in ipairs(updates) do
            if u.time >= (tonumber(seen[u.source]) or 0) then
                seen[u.source] = u.time
                if u.id then seen["url:"..u.source]=u.url end
            end
        end
        self:_set_seen(entry.book_id, seen)
    end

    UIManager:show(ConfirmBox:new{
        text = "云端有更新的进度：\n" .. table.concat(parts, "\n") .. "\n\n要跳过去吗？",
        ok_text = "跳转",
        cancel_text = "忽略",
        ok_callback = function()
            if not unchanged() then return end
            WebDAV.download(self, newest.url, function(ok, remote, err)
                if not unchanged() or (self.ui and self.ui.document) ~= document then return end
                if not ok or not remote then
                    show("墨桥：下载失败 —— " .. WebDAV.describe_error(err))
                    return
                end
                Life.nextTick(UIManager, function()
                    -- 已经问过用户了,这里别再问第二遍
                    if not unchanged() or (self.ui and self.ui.document) ~= document then return end
                    if remote.book_id ~= entry.book_id or (newest.id and (type(remote.device_id) ~= "string"
                            or hex(remote.device_id) ~= newest.id)) then
                        show("墨桥：远端记录身份不一致，已取消跳转。") return
                    end
                    WebDAV.confirm_jump(self, remote, { already_confirmed = true, on_applied = remember })
                end)
            end)
        end,
        cancel_callback = remember,
    })
end

-- KOReader 调用这个方法，把插件菜单加入主菜单；显示前再提升为独立页签。
function InkBridge:addToMainMenu(menu_items)
    menu_items.inkbridge = {
        icon = "inkbridge-bridge",
        text = Meta.inkbridge_title,
        sub_item_table_func = function()
            local items = {
                { text = "上传", icon = "move.up", callback = function() self:upload_current() end },
                { text = "下载", icon = "move.down", callback = function() self:download_current() end },
                { text = "同步状态", icon = "cre.render.reload",
                    help_text = "查看当前书、本地位置和同步目标，不联网不写入",
                    callback = function() self:show_sync_status() end },
                { text = "同步设置", icon = "appbar.settings",
                    sub_item_table_func = function() return self:_sync_menu() end },
                { text = "插件更新", icon = "appbar.tools",
                    sub_item_table_func = function() return self:_about_menu() end },
                { text = "Web 后台", icon = "wifi", help_text = "扫码后在手机网页传书或修改 WebDAV 配置",
                    callback = function() self:web_admin() end },
            }
            if not self:_has_server() then
                items[#items + 1] = { text = "尚未设置云同步，点此配置", _inkbridge_setup = true,
                    callback = function() WebDAV.pick_server(self) end }
            end
            return items
        end,
    }
    menu_items.inkbridge_book = {
        icon = "inkbridge-ink", text = "墨 · 书籍调校",
        sub_item_table_func = function()
            local function readerAction(module, method)
                return function()
                    local reader = self.ui
                    if reader and reader.document and reader[module] and type(reader[module][method]) == "function" then
                        reader[module][method](reader[module])
                    else show("墨：请先打开一本书，再使用这项功能。") end
                end
            end
            local function available(module, method)
                return function()
                    return self.ui and self.ui.document ~= nil and self.ui[module]
                        and type(self.ui[module][method]) == "function" or false
                end
            end
            return {
                { text = "书籍重构", icon = "appbar.typeset",
                    help_text = "提取纯文字、整理章节并另存 EPUB，保留原书；请先打开 EPUB 小说",
                    callback = function() require("inkbridge_rebuild_ui").show(self) end },
                { text = "章节跳转", icon = "appbar.navigation", enabled_func = available("toc", "onShowToc"),
                    callback = readerAction("toc", "onShowToc") },
                { text = "内容搜索", icon = "appbar.search", enabled_func = available("search", "onShowFulltextSearchInput"),
                    callback = readerAction("search", "onShowFulltextSearchInput") },
                { text = "快速跳转", icon = "chevron.right", enabled_func = available("gotopage", "onShowGotoDialog"),
                    callback = readerAction("gotopage", "onShowGotoDialog") },
                { text = "阅读显示", icon = "appbar.pageview",
                    sub_item_table_func = function() return self:_display_menu() end },
                { text = "首页", icon = "home", callback = function() require("inkbridge_home").show(self) end },
            }
        end,
    }
end

-- 用户卸载插件时清理 InkBridge 自己保存的设置。
-- 这里只删除设置，不删除书籍、.sdr 或 Moon+ 文件。
function InkBridge:deletePluginSettings()
    stopNetworkTasks()
    recent_checks = {}
    self.server = nil
    for instance in pairs(instances) do instance.server = nil end
    local settings = G_reader_settings
    for _,key in ipairs({"inkbridge_webdav_server","inkbridge_library_webdav_server","inkbridge_library_downloads",
            "inkbridge_library_local_folder","inkbridge_library_keep_files","inkbridge_library_view","inkbridge_home_layout"}) do
        settings:delSetting(key)
    end
    for key in pairs(settings.data or {}) do
        if type(key) == "string" and (key:match("^inkbridge_seen:") or key:match("^inkbridge_moon_fp:")
                or key:match("^inkbridge_moon_metrics:") or key:match("^inkbridge_moon_coordinate_metrics:")) then
            settings:delSetting(key)
        end
    end
    dashboardEvent("stop")
    G_reader_settings:delSetting("inkbridge_dashboard")
    local dir = DataStorage:getSettingsDir() .. "/inkbridge/dashboard/"
    os.remove(dir .. "current.png")
    os.remove(dir .. "next.part")
    G_reader_settings:delSetting(ReadingSkin.DEVICE_SETTING)
    ReadingSkin.reset(self.ui)
    require("inkbridge_home").setAuto(false)
    G_reader_settings:delSetting("inkbridge_home_auto")
    G_reader_settings:delSetting("inkbridge_home_history")
    G_reader_settings:delSetting("inkbridge_device_id")
    G_reader_settings:delSetting("inkbridge_device_label")
    G_reader_settings:delSetting(IPv6.setting)
    G_reader_settings:delSetting("inkbridge_moon_dir")
    G_reader_settings:delSetting("inkbridge_moon_txt_profile")
    G_reader_settings:delSetting("inkbridge_moon_book_ref")
    G_reader_settings:delSetting("inkbridge_moon_writer_ref")
    G_reader_settings:delSetting("inkbridge_moon_auto_push")
    G_reader_settings:delSetting("inkbridge_auto_check")
    G_reader_settings:delSetting("inkbridge_platform")
end

return InkBridge
