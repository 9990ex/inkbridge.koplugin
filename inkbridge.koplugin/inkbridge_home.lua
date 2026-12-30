-- 正在阅读与目录书库；完整同步记录按需展开。
-- 不复制 SimpleUI/ZenOS 的全局补丁，不接管阅读器排版或同步算法。
local Home = { AUTO = "inkbridge_home_auto", PREVIOUS = "inkbridge_home_previous_start" }
local Life = require("inkbridge_lifecycle")
Home.LAYOUT = "inkbridge_home_layout"
local profiles = {
    compact = { padding = 12, gap = 4, inset = 10, header = 128 },
    normal = { padding = 16, gap = 8, inset = 12, header = 144 },
    large = { padding = 24, gap = 12, inset = 16, header = 164 },
}
function Home.layoutOptions()
    local saved = G_reader_settings:readSetting(Home.LAYOUT)
    saved = type(saved) == "table" and saved or {}
    local order, seen = {}, {}
    for _, key in ipairs(type(saved.order) == "table" and saved.order or {}) do
        if (key == "clock" or key == "latest" or key == "older") and not seen[key] then
            order[#order + 1], seen[key] = key, true
        end
    end
    for _, key in ipairs({ "clock", "latest", "older" }) do
        if not seen[key] then order[#order + 1] = key end
    end
    return { density = profiles[saved.density] and saved.density or "normal", order = order }
end
function Home.setLayout(density, order)
    G_reader_settings:saveSetting(Home.LAYOUT, { density = density, order = order })
end

-- 只清理展示名称；原始文件路径、书籍身份与缓存内容始终不变。
function Home.displayTitle(value)
    local title = type(value) == "string" and value or ""
    title = title:gsub("%.[eE][pP][uU][bB]$", ""):gsub("%.[tT][xX][tT]$", "")
        :gsub("%.[pP][dD][fF]$", ""):gsub("%.[mM][oO][bB][iI]$", "")
    local function source_tag(group)
        local lower = group:lower()
        if lower:find("z-library", 1, true) or lower:find("z-lib.", 1, true)
                or lower:find("1lib.", 1, true) then return "" end
        return group
    end
    title = title:gsub("%b()", source_tag):gsub("%b[]", source_tag)
        :gsub("_+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    return title ~= "" and title or "未命名书籍"
end

-- 书库保留文件后缀；首页仍使用简洁书名，不把不同格式显示成同一个文件名。
function Home.libraryFilename(value)
    local title = Home.displayTitle(value)
    local suffix = type(value) == "string" and value:match("(%.[%w]+)$")
    if suffix and title:sub(-#suffix):lower() ~= suffix:lower() then title = title .. suffix end
    return title, suffix and suffix:sub(2):upper() or nil
end

function Home.setAuto(enabled)
    if enabled then
        if not G_reader_settings:readSetting(Home.AUTO) then
            G_reader_settings:saveSetting(Home.PREVIOUS, {
                value = G_reader_settings:readSetting("start_with"),
            })
        end
        G_reader_settings:saveSetting("start_with", "filemanager")
    else
        local previous = G_reader_settings:readSetting(Home.PREVIOUS)
        if previous and G_reader_settings:readSetting("start_with") == "filemanager" then
            if previous.value then G_reader_settings:saveSetting("start_with", previous.value)
            else G_reader_settings:delSetting("start_with") end
        end
        G_reader_settings:delSetting(Home.PREVIOUS)
    end
    G_reader_settings:saveSetting(Home.AUTO, enabled and true or false)
end

function Home.attach(plugin)
    if not plugin.ui or plugin.ui.document then return end
    local fm = plugin.ui
    -- 只挂接当前文件管理器实例的 Home 动作，不修改共享类或主目录设置。
    -- 原生文件管理器左上角房子／Home 键应能回到墨桥首页。
    if not fm._inkbridge_home_route and type(fm.onHome) == "function" then
        local native_home = fm.onHome
        fm._inkbridge_home_route = true
        fm.onHome = function(self, ...)
            if G_reader_settings:readSetting(Home.AUTO) then
                Home.show(plugin)
                return true
            end
            return native_home(self, ...)
        end
    end
    if not Home.pending and not (G_reader_settings:readSetting(Home.AUTO)
            and G_reader_settings:readSetting("start_with") == "filemanager") then return end
    Home.pending = nil
    Life.nextTick(require("ui/uimanager"), function()
        local Reader = package.loaded["apps/reader/readerui"]
        if not (Reader and Reader.instance) then Home.show(plugin) end
    end)
end

-- 仅保留一个本地根目录的首屏文字，不保留书目、阅读记录、控件或操作回调。
local local_preview
local function previewStamp(root)
    local stat = require("libs/libkoreader-lfs").attributes(root)
    if type(stat) == "table" and stat.mode == "directory" then return stat.modification end
end

local function takePreview(data, options)
    local saved = local_preview
    local_preview = nil
    if not saved or saved.root ~= data.root or saved.sort ~= options.sort or saved.mode ~= options.mode
            or saved.density ~= options.density or #data.books > 0 or data.query or data.directory then return end
    local age = os.time() - saved.time
    if age >= 0 and age <= 60 and previewStamp(data.root) == saved.stamp then return saved.rows end
end

local function savePreview(data, options, entries, count)
    local_preview = nil
    if data.skipped > 0 or data.query or #entries == 0 or #data.root > 1024
            or data.directory ~= data.root:gsub("^/+", ""):gsub("/+$", "") then return end
    local stamp = previewStamp(data.root)
    if not stamp then return end
    local rows, bytes = {}, 0
    for i = 1, math.min(count, #entries, 24) do
        local entry = entries[i]
        bytes = bytes + #entry.title
        if bytes > 8192 then break end
        rows[i] = { title = entry.title, folder = entry.is_folder }
    end
    if #rows > 0 then
        local_preview = { root = data.root, sort = options.sort, mode = options.mode, density = options.density,
            stamp = stamp, time = os.time(), rows = rows }
    end
end

-- P7 上 KOReader v2026.07.1 返回非墨水屏；仅在本地书库补充识别，不接管宿主刷新。
local function useEinkLibrary(device)
    if device.hasEinkScreen and device:hasEinkScreen() then return true end
    if not (device.isAndroid and device:isAndroid()) then return false end
    local ok, android = pcall(require, "android")
    local prop = ok and type(android) == "table" and android.prop
    return type(prop) == "table" and type(prop.brand) == "string" and type(prop.model) == "string"
        and prop.brand:lower() == "hanvon" and prop.model:lower() == "p7"
end

-- 首击后到达的上传成功提示可以留在书库上方；不越过设置、确认框或其他页面。
local function canEnterLibrary(UI, page)
    local top = UI:getTopmostVisibleWidget()
    if top == page then return true end
    if not (top and top.inkbridge_upload_success and UI.topdown_widgets_iter) then return false end
    for widget in UI:topdown_widgets_iter() do
        if not widget.invisible and not widget.inkbridge_upload_success then return widget == page end
    end
    return false
end

-- 墨水屏从底栏进入本地书库时，先等异步扫描的第一批结果。小目录只绘制成品；
-- 第一批未读完则将同一个扫描任务交给书库页，保留停止按钮和后续进度。
local function openLocalTab(plugin, page, root, Library, History, UI)
    if page.opening_library then return end
    local job = { owner = page }
    page.opening_library = job
    local function current()
        return Home.instance == job.owner and not job.owner.closing
            and Library.localRoot(plugin) == root
    end
    local function enter(data)
        if page.opening_library ~= job then return end
        page.opening_library = nil
        if not current() or not canEnterLibrary(UI, page) then
            job.cancel()
            return
        end
        data.source, data.root = "local", root
        page:leave()
        Home.show(plugin, "library", 1, data)
    end
    job.done = function(ok, result, skipped, folders)
        if page.opening_library ~= job then return end
        if not ok then return enter{ error = result, skipped = skipped } end
        local books = Library.localCatalog(result, History.load().books, nil, require("inkbridge_state").book_id, true)
        enter{ books = books, folders = folders, skipped = skipped, save_preview = true }
    end
    job.progress = function(value)
        job.first_progress = value
        enter{ loading = true, initial_scan = job }
    end
    job.cancel = Library.scanLocal(root, function(...) return job.done(...) end, {
        is_current = current, progress = function(value) job.progress(value) end,
    })
end

function Home.show(plugin, view, history_page, library_data, previous_list)
    view = view == "history" and "history" or view == "library" and "library" or "reading"
    history_page = math.max(1, math.floor(tonumber(history_page) or 1))
    local UIManager = require("ui/uimanager")
    if plugin.ui and plugin.ui.document then
        Home.pending = true
        plugin.ui:onHome()
        return
    end
    if Home.instance then return end
    if view == "library" then
        library_data = library_data or { source = "local", loading = true }
        library_data.books = library_data.books or {}
        library_data.skipped = library_data.skipped or 0
    end
    local InputContainer = require("ui/widget/container/inputcontainer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local LeftContainer = require("ui/widget/container/leftcontainer")
    local TopContainer = require("ui/widget/container/topcontainer")
    local LineWidget = require("ui/widget/linewidget")
    local TextWidget = require("ui/widget/textwidget")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local Button = require("ui/widget/button")
    local GestureRange = require("ui/gesturerange")
    local Geom = require("ui/geometry")
    local Font = require("ui/font")
    local Material = require("inkbridge_material")
    local Device = require("device")
    local Screen = Device.screen
    local History = require("inkbridge_home_history")
    local InfoMessage = Material.widget("infomessage")
    local ConfirmBox = Material.widget("confirmbox")
    local ButtonDialog = Material.widget("buttondialog")
    local Blitbuffer = require("ffi/blitbuffer")
    local W, H = Screen:getWidth(), Screen:getHeight()
    local function px(n) return Screen:scaleBySize(n) end
    local layout = Home.layoutOptions()
    local profile = profiles[layout.density]
    local pad = px(profile.padding)
    local width = W - 2 * pad
    local button_height = px(Material.button_height or 48)
    local content_width = width
    local Page = InputContainer:extend{ name = "inkbridge_home", covers_fullscreen = true }
    local page = Page:new{ dimen = Geom:new{ w = W, h = H } }
    Home.instance = page
    page.view = view
    page.library_data = library_data

    function page:stopClock()
        if self.tick then UIManager:unschedule(self.tick) end
    end
    function page:stopScan()
        if self.opening_library then
            local job = self.opening_library
            self.opening_library = nil
            job.cancel()
        end
        if self.cancel_scan then self.cancel_scan(); self.cancel_scan = nil end
        if self.progress_tick then UIManager:unschedule(self.progress_tick); self.progress_tick = nil end
    end
    function page:stopReads()
        if self.cancel_refresh then self.cancel_refresh(); self.cancel_refresh = nil end
        if self.cancel_book then self.cancel_book(); self.cancel_book = nil end
    end
    function page:interruptRemote()
        if self.closing or not library_data or not library_data.loading or library_data.source ~= "webdav" then return end
        self:stopScan()
        library_data.loading, library_data.error = false, "扫描已中断，请重试。"
        if self.library_status then self.library_status:setText(library_data.error) end
        if self.scan_control then self.scan_control:setText("重试", self.scan_control.width) end
        if not self.suspended and Life.active() then UIManager:setDirty(self, "ui", self.breadcrumb.dimen) end
    end
    function page:onCloseWidget()
        self.closing = true
        self:stopClock()
        self:stopReads()
        self:stopScan()
        if self.cancel_preview then self.cancel_preview() end
        if self.cancel_download then self.cancel_download() end
        if Home.instance == self then Home.instance = nil end
    end
    function page:leave(refresh_type)
        UIManager:close(self, refresh_type == nil and "ui" or refresh_type)
    end
    -- 原生退出和重启会关闭文件管理器；首页也要退出窗口栈并清理任务。
    function page:onExit() self:leave(false) end
    function page:onRestart() self:leave(false) end
    function page:onHomeBack()
        if view == "library" and library_data.query then
            library_data.query = nil
            self:leave()
            Home.show(plugin, "library", library_data.before_search or 1, library_data)
            return true
        end
        if view == "library" and library_data.directory
                and require("inkbridge_library").viewOptions().mode == "folders" then
            local parent = require("inkbridge_library").parentFolder(library_data.directory, library_data.root)
            if parent ~= library_data.directory then
                library_data.directory = parent
                self:leave()
                Home.show(plugin, "library", (library_data.folder_pages or {})[parent] or 1, library_data)
                return true
            end
        end
        self:leave()
        if view == "history" or view == "library" then Home.show(plugin) end
        return true
    end
    function page:onSuspend()
        local_preview = nil
        self.suspended = true
        self:stopClock()
        self:stopReads()
        self:interruptRemote()
        if self.opening_library then self:stopScan() end
        if self.cancel_scan and library_data and library_data.source == "local" then
            self.scan_suspended = true
            self:stopScan()
        end
        if self.cancel_download then self.cancel_download() end
        if self.cancel_preview and self.preview_running then
            self.cancel_preview()
            self.preview_cancelled, self.preview_running = true, false
        end
    end
    function page:onResume()
        if Home.instance ~= self or self.closing then return end
        self.suspended = false
        if self.scan_suspended then
            self.restart_local_scan("local")
        elseif self.preview_cancelled then
            self:leave()
            Home.show(plugin, view, history_page, library_data)
        elseif self.tick then self.tick() end
    end
    function page:onShowingReader() self:leave() end
    function page:onSetDimensions()
        self:leave()
        Life.nextTick(UIManager, function() Home.show(plugin, view, history_page, library_data) end)
        return true
    end
    page.key_events = { HomeBack = { { Device.input.group.Back } } }
    local menu = plugin.ui and plugin.ui.menu
    if Device:isTouchDevice() and menu and type(menu.onSwipeShowMenu) == "function" then
        local menu_zone = G_defaults:readSetting("DTAP_ZONE_MENU")
        local extended_zone = G_defaults:readSetting("DTAP_ZONE_MENU_EXT")
        page:registerTouchZones({
            {
                id = "inkbridge_home_menu_swipe",
                ges = "swipe",
                screen_zone = {
                    ratio_x = menu_zone.x, ratio_y = menu_zone.y,
                    ratio_w = menu_zone.w, ratio_h = menu_zone.h,
                },
                handler = function(ges) return menu:onSwipeShowMenu(ges) end,
            },
            {
                id = "inkbridge_home_menu_swipe_ext",
                ges = "swipe",
                screen_zone = {
                    ratio_x = extended_zone.x, ratio_y = extended_zone.y,
                    ratio_w = extended_zone.w, ratio_h = extended_zone.h,
                },
                overrides = { "inkbridge_home_menu_swipe" },
                handler = function(ges) return menu:onSwipeShowMenu(ges) end,
            },
        })
    end

    local muted = Blitbuffer.COLOR_DARK_GRAY
    local function gap(n) return VerticalSpan:new{ width = px(n * profile.gap / 8) } end
    local function rule(heavy, rule_width)
        return LineWidget:new{
            dimen = Geom:new{ w = rule_width or content_width, h = math.max(1, px(heavy and 2 or 1)) },
            background = Blitbuffer.COLOR_LIGHT_GRAY,
        }
    end
    local function text(value, size, opts)
        opts = opts or {}
        local face = Font:getFace(opts.serif and "NotoSerif-Regular.ttf" or "cfont", size or 17)
        local line_height = opts.line_height or 0.3
        return TextBoxWidget:new{
            text = value, width = opts.width or content_width, face = face,
            bold = opts.bold, fgcolor = opts.muted and muted or Blitbuffer.COLOR_BLACK,
            alignment = opts.align or "left",
            line_height = line_height,
            height = opts.lines and math.floor(face.size * (1 + line_height) + 0.5) * opts.lines or nil,
            height_adjust = opts.lines ~= nil, height_overflow_show_ellipsis = opts.lines ~= nil,
        }
    end
    local function action(label, callback, opts)
        opts = opts or {}
        return Material.button{ text = label, callback = callback, width = opts.width,
            show_parent = page, size = opts.size or 14, bold = opts.bold,
            icon = opts.icon, selected = opts.selected,
            height = button_height }
    end
    local function spread(left, right, row_width)
        return HorizontalGroup:new{ align = "center", left,
            HorizontalSpan:new{ width = math.max(0, (row_width or content_width) - left:getSize().w - right:getSize().w) }, right }
    end
    local weekdays = { "星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六" }
    local date_width = math.min(px(158), math.floor(width * 0.4))
    local date_line = view == "reading" and TextWidget:new{ text = os.date("%Y / %m / %d"),
        face = Font:getFace("cfont", 15), width = date_width }
    local weekday = view == "reading" and TextWidget:new{ text = weekdays[tonumber(os.date("%w")) + 1],
        face = Font:getFace("cfont", 15), width = date_width }
    local lunar_date = view == "reading" and TextWidget:new{ text = require("inkbridge_calendar").format(),
        face = Font:getFace("cfont", 14), width = date_width }
    local clock = view == "reading" and TextWidget:new{ text = os.date("%H:%M"),
        face = Font:getFace("cfont", layout.density == "compact" and 34 or 42),
        max_width = width - date_width, padding = 0 }
    local header, clock_region
    page.tick = function()
        page:stopClock()
        if view ~= "reading" or page.suspended or page.closing or Home.instance ~= page then return end
        clock:setText(os.date("%H:%M"))
        date_line:setText(os.date("%Y / %m / %d"))
        weekday:setText(weekdays[tonumber(os.date("%w")) + 1])
        lunar_date:setText(require("inkbridge_calendar").format())
        UIManager:setDirty(page, "ui", clock_region and clock_region.dimen or header and header.dimen or clock.dimen)
        UIManager:scheduleIn(60 - tonumber(os.date("%S")), page.tick)
    end

    local content = VerticalGroup:new{ align = "left" }
    local function checkedFile(book)
        local Files = require("inkbridge_book_files")
        local ok, now, err = pcall(Files.snapshot, book.file)
        if ok and Files.matches(book, now) then return now end
        UIManager:show(InfoMessage:new{ text = ok and err or "本机书籍已变化或无法核对，请刷新书库。", timeout = 6 })
    end
    local function openBook(book, record)
        if Home.instance ~= page or page.closing or page.suspended or not Life.active() then return end
        if view == "library" then
            if record and book.book_id ~= book.id then
                UIManager:show(InfoMessage:new{ text = "记录与本机书籍不符，请刷新书库。", timeout = 5 })
                return
            end
            if not checkedFile(book) then return end
        elseif require("libs/libkoreader-lfs").attributes(book.file, "mode") ~= "file" then
            UIManager:show(InfoMessage:new{ text = "这本书已移动或不存在，请从书库重新打开。" })
            return
        elseif not book.book_id or require("inkbridge_state").book_id(book.file) ~= book.book_id then
            UIManager:show(InfoMessage:new{ text = "原书版本无法核对，请从书库重新打开。", timeout = 5 })
            return
        end
        local epoch = Life.epoch
        page:leave()
        require("apps/reader/readerui"):showReader(book.file, nil, nil, nil, function(reader)
            if not record or not Life.active(epoch) then return end
            Life.nextTick(UIManager, function()
                if not reader.document or reader.document.file ~= book.file then return end
                local id = require("inkbridge_state").book_id(book.file, reader)
                if not book.book_id or id ~= book.book_id then
                    UIManager:show(InfoMessage:new{ text = "原书版本无法核对，已打开书籍但未跳转旧记录。" })
                    return
                end
                require("inkbridge_webdav").confirm_jump({ ui = reader }, {
                    book_id = id,
                    text_anchor = record.text, anchor_skip = record.anchor_skip, require_unique_text = true,
                    character_percent = record.percent,
                    device_label = record.source,
                }, { home_replay = true })
            end)
        end)
    end

    local Row = InputContainer:extend{}
    function Row:onHomeRecord() self.callback(); return true end
    local function recordRow(widget, callback)
        local frame = FrameContainer:new{ padding = 0, margin = 0, bordersize = 0, widget }
        local row = Row:new{ frame, callback = callback }
        row.ges_events = { HomeRecord = { GestureRange:new{
            ges = "tap", range = function() return frame.dimen end,
        } } }
        return row
    end
    local function metadata(record)
        local stamp, original = History.format_time(record)
        return (record.source or "墨桥") .. " · " .. stamp .. (original and "" or " 读取")
    end
    local function percentage(record)
        local p = record and tonumber(record.percent)
        if p and p == p and p >= 0 and p <= 1 then return string.format("%.1f%%", p * 100) end
        return nil
    end
    local function showRecords(book)
        local paragraphs, targets = { book.title }, {}
        local viewer
        for i, record in ipairs(book.records) do
            local r = record
            paragraphs[#paragraphs + 1] = "记录 " .. i .. "  ·  " .. metadata(r)
                .. (percentage(r) and " · " .. percentage(r) or "")
                .. (r.chapter and r.chapter ~= "" and ("\n" .. r.chapter) or "")
                .. "\n" .. (r.excerpt and r.excerpt ~= "" and r.excerpt or History.anchorText(r.text, r.anchor_skip))
                .. (r.excerpt and r.excerpt ~= "" and ("\n原同步锚点：" .. r.text) or "")
                .. (r.note and r.note ~= "" and "\n" .. r.note or "")
            targets[#targets + 1] = { text = "打开记录 " .. i, callback = function()
                UIManager:close(viewer)
                openBook(book, r)
            end }
        end
        viewer = Material.widget("textviewer"):new{
            title = "同步记录", text = table.concat(paragraphs, "\n\n"),
            buttons_table = { targets, {{ text = "返回", callback = function() UIManager:close(viewer) end }} },
        }
        local native_close = viewer.onCloseWidget
        function viewer:onCloseWidget()
            if native_close then native_close(self) end
            if Home.instance == page then page.tick() end
        end
        page:stopClock()
        UIManager:show(viewer)
    end
    local function manageBook(book)
        local dialog
        dialog = ButtonDialog:new{
            title = "管理书籍",
            buttons = {
                {{ text = "查看同步记录", callback = function()
                    UIManager:close(dialog)
                    showRecords(book)
                end }},
                {{ text = "取消", callback = function() UIManager:close(dialog) end }},
            },
        }
        UIManager:show(dialog)
    end
    local Library = require("inkbridge_library")
    local Download = require("inkbridge_library_download")
    local library_options = view == "library" and Library.viewOptions()
    if library_options then
        local saved_view = G_reader_settings:readSetting(Library.VIEW_KEY)
        if type(saved_view) ~= "table" or saved_view.density == nil then
            library_options.density = layout.density
        end
    end
    local top_pad = library_options and px(library_options.density == "compact" and 4 or 8) or pad
    -- 底边距仅由全局布局决定，单独调整书库行高也不移动导航。
    local bottom_pad = px(layout.density == "compact" and 4 or 8)
    local library_entries, page_list
    local function rebuildLibrary(number)
        page:leave()
        Home.show(plugin, "library", number or 1, library_data)
    end
    local function goFolder(path, target)
        local data = library_data
        if not data.query and library_options.mode == "folders" then
            data.folder_pages[data.directory] = page.library_page
        end
        if library_options.mode ~= "folders" then Library.setViewOption("mode", "folders") end
        data.directory, data.query, data.locate = path, nil, target
        rebuildLibrary(data.folder_pages[path])
    end
    local function libraryInput(create)
        local data, dialog = library_data
        if data.loading or not data.root then return end
        dialog = Material.widget("inputdialog"):new{
            title = create and "在当前目录新建文件夹" or "搜索整个书库 · 文件名或文件夹", input = create and "" or data.query or "",
            buttons = {{ { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                { text = create and "创建" or "搜索", is_enter_default = true, callback = function()
                    if Home.instance ~= page then return end
                    local query = dialog:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
                    if create then
                        local path, err = Library.createFolder(plugin, data, query)
                        if not path then UIManager:show(InfoMessage:new{ text = err, timeout = 5 }); return end
                        UIManager:close(dialog)
                        goFolder(path)
                        return
                    end
                    UIManager:close(dialog)
                    if query == "" then
                        if data.query then page:onHomeBack() end
                        return
                    end
                    if not data.query then data.before_search = page.library_page end
                    data.query = query
                    rebuildLibrary()
                end } }},
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
    end
    local function openLibrary(source)
        if Home.instance ~= page then return end
        if type(source) ~= "string" then source = library_data and library_data.source or "local" end
        local previous = library_data
        if not previous and source == "local" and useEinkLibrary(Device) then
            local root = Library.localRoot(plugin)
            if root then return openLocalTab(plugin, page, root, Library, History, UIManager) end
        end
        local data = { source = source, loading = true }
        local reuse = previous and previous.source == source and
            ((source == "local" and previous.root == Library.localRoot(plugin)) or
             (source == "webdav" and Library.same_target(previous.book_server, Library.target(plugin))))
        if reuse then
            data.before_search = previous.before_search
            data.books, data.folders = previous.books, previous.folders
            data.directory, data.folder_pages = previous.directory, previous.folder_pages
            data.query, data.root = previous.query, previous.root
            data.book_server = previous.book_server
            data.scan_scope = previous.scan_scope
        end
        page:leave()
        Home.show(plugin, "library", reuse and page.library_page or 1, data)
    end
    local function chooseLibraryFolder()
        local source = library_data.source
        local function chosen(ok, message)
            if not ok then UIManager:show(InfoMessage:new{ text = message, timeout = 6 }); return end
            Life.nextTick(UIManager, function()
                if Home.instance == page then openLibrary(source) end
            end)
        end
        if source == "local" then Library.pickLocalFolder(plugin, chosen)
        elseif not Library.pickFolder(plugin, chosen) then
            UIManager:show(InfoMessage:new{ text = "KOReader WebDAV 目录选择器不可用。", timeout = 6 })
        end
    end
    local function adjustLibraryList()
        local dialog
        local function option(key, value, label)
            return { text = label, selected = library_options[key] == value, callback = function()
                Library.setViewOption(key, value)
                UIManager:close(dialog)
                rebuildLibrary()
            end }
        end
        dialog = ButtonDialog:new{ title = "列表调整 · 行高与排序", list = true, buttons = {
            { option("density", "compact", "紧凑"), option("density", "normal", "标准"), option("density", "large", "宽松") },
            { option("sort", "name", "名称升序"), option("sort", "descending", "名称降序") },
            { option("sort", "modified", "最近修改优先"), option("sort", "size", "大文件优先") },
            {{ text = "返回书库", callback = function() UIManager:close(dialog) end }},
        } }
        UIManager:show(dialog)
    end
    local function askDownload(book)
        if Home.instance ~= page or page.closing or book.file then return end
        if Download.running then
            UIManager:show(InfoMessage:new{ text = "已有下载任务，请稍候。", timeout = 3 })
            return
        end
        local server = library_data.book_server
        if not server or not Library.same_target(server, Library.target(plugin)) then
            UIManager:show(InfoMessage:new{ text = "WebDAV 书库目标已变化，请刷新书目。", timeout = 6 })
            return
        end
        local root = Download.root(plugin)
        local function current()
            return Home.instance == page and not page.closing and Library.same_target(server, Library.target(plugin))
                and Download.root(plugin) == root
        end
        local function prompt(reason)
            local confirm, used
            local title = Home.displayTitle(book.title)
            local size = Library.sizeLabel(tonumber(book.remote.item and book.remote.item.filesize))
            confirm = ConfirmBox:new{ text = (reason and (reason .. "\n\n") or "")
                .. (reason and "重新下载《" or "下载《") .. title .. "》？" .. (size and (" · " .. size) or "")
                .. "\n保存到：" .. tostring(root or "未设置") .. "\n保留子目录；同名文件另存，不覆盖。",
            ok_text = reason and "重试" or "下载", ok_callback = function()
                if used or Home.instance ~= page or page.closing then return end
                used = true
                UIManager:close(confirm)
                if book.file or Download.running then return end
                if not current() then
                    UIManager:show(InfoMessage:new{ text = "书库或保存目录已变化，请刷新后再下载。", timeout = 5 })
                    return
                end
                if page.book_menu then UIManager:close(page.book_menu); page.book_menu = nil end
                local update_progress, close_progress = require("inkbridge_download_progress").show(
                    Home.displayTitle(book.title), book.remote.item and book.remote.item.filesize, function()
                    if page.cancel_download then page.cancel_download() end
                end)
                local completed, epoch = false, Life.epoch
                local cancel = Download.start(Library.client(plugin, server), book, root, function(ok, message, file, status)
                    if completed then return end
                    completed = true
                    page.cancel_download = nil
                    close_progress()
                    if Home.instance ~= page or page.closing or page.suspended or not Life.active(epoch) then return end
                    if status == "retry" and not file and current() then
                        prompt(message)
                        return
                    end
                    if ok then rebuildLibrary(page.library_page) end
                    UIManager:show(InfoMessage:new{ text = message, timeout = ok and 5 or 8 })
                end, current, update_progress)
                if not completed then page.cancel_download = cancel end
            end }
            UIManager:show(confirm)
        end
        prompt()
    end
    local function showLibraryBook(book)
        local data, rows = library_data, {}
        if book.remote then
            rows[#rows + 1] = { text = book.file and "已下载 · 本机可读" or "未下载 · 仅云端", dim = true }
            rows[#rows + 1] = { text = book.file and "已下载" or "下载书籍", icon = "move.down",
                enabled = not book.file and not data.loading, callback = function() askDownload(book) end }
        end
        if book.file then
            rows[#rows + 1] = { text = "打开书籍", callback = function()
                UIManager:close(page.book_menu)
                openBook(book)
            end }
            rows[#rows + 1] = { text = "本地文件 · " .. book.file, dim = true }
            local Files = require("inkbridge_book_files")
            local function currentFile() return plugin.ui and plugin.ui.document and plugin.ui.document.file end
            local function result(ok, message)
                UIManager:show(InfoMessage:new{ text = message, timeout = 7 })
                if ok then
                    UIManager:close(page.book_menu)
                    openLibrary(library_data.source)
                end
            end
            local function editFilename(done)
                local original = checkedFile(book)
                if not original then return end
                local dialog
                dialog = Material.widget("inputdialog"):new{
                    title = "编辑文件名（保留扩展名）", input = book.file:match("([^/]+)$"),
                    buttons = {{ { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
                        { text = "改名", callback = function()
                            local ok, message = Files.rename(original, dialog:getInputText(), currentFile())
                            if ok then
                                UIManager:close(dialog)
                                done(message)
                            else UIManager:show(InfoMessage:new{ text = message, timeout = 6 }) end
                        end } }},
                }
                UIManager:show(dialog)
                dialog:onShowKeyboard()
            end
            local function askDelete(purge, dialog)
                    local original = checkedFile(book)
                    if not original then return end
                    local confirm
                    confirm = ConfirmBox:new{
                        text = "永久删除本地书籍文件？\n" .. book.file .. "\n\n"
                            .. (purge and "同时删除本机阅读进度、书签、批注和墨桥缓存。" or "保留本机阅读进度、书签、批注和墨桥缓存。")
                            .. "\n云端文件和记录不变。",
                        ok_text = "确认删除", ok_callback = function()
                            UIManager:close(confirm)
                            local ok, message = Files.delete(original, purge, currentFile())
                             if ok and dialog then UIManager:close(dialog) end
                            result(ok, message)
                        end,
                    }
                    UIManager:show(confirm)
            end
            rows[#rows + 1] = { text = "文件存留 · " .. (Files.kept(book.file) and "已标记保留" or "正常"),
                short_text = "文件存留", icon = "bookmark", callback = function()
                local dialog
                dialog = ButtonDialog:new{
                    title = "文件存留 · " .. Home.displayTitle(book.title), buttons = {
                        {{ text = Files.kept(book.file) and "取消保留标记" or "标记保留（阻止删除）",
                            short_text = Files.kept(book.file) and "取消保留" or "标记保留", icon = "bookmark", callback = function()
                            if not checkedFile(book) then return end
                            Files.setKept(book.file, not Files.kept(book.file))
                            UIManager:close(dialog); UIManager:close(page.book_menu); showLibraryBook(book)
                        end }},
                        {{ text = "删除文件，保留阅读数据", short_text = "仅删文件", enabled = not Files.kept(book.file), callback = function() askDelete(false, dialog) end }},
                        {{ text = "删除文件及本机阅读数据", short_text = "文件及数据", enabled = not Files.kept(book.file), callback = function() askDelete(true, dialog) end }},
                        {{ text = "返回", callback = function() UIManager:close(dialog) end }},
                    },
                }
                UIManager:show(dialog)
            end }
            rows[#rows + 1] = { text = "删除文件", icon = "cancel", enabled = not Files.kept(book.file), callback = function()
                local dialog
                dialog = ButtonDialog:new{ title = "删除文件", buttons = {
                    {{ text = "删除文件，保留阅读数据", short_text = "仅删文件", icon = "cancel",
                        callback = function() askDelete(false, dialog) end }},
                    {{ text = "删除文件及本机阅读数据", short_text = "文件及数据", icon = "cancel",
                        callback = function() askDelete(true, dialog) end }},
                    {{ text = "返回", callback = function() UIManager:close(dialog) end }},
                } }
                UIManager:show(dialog)
            end }
            if book.file:lower():sub(-5) == ".epub" then
                rows[#rows + 1] = { text = "EPUB 元数据", icon = "edit", callback = function()
                    UIManager:close(page.book_menu)
                    require("inkbridge_book_metadata").show(plugin, book.file, {
                        book = book,
                        finished = function() if Home.instance == page then openLibrary(library_data.source) end end,
                    })
                end }
            else
                rows[#rows + 1] = { text = "编辑文件名", icon = "edit", callback = function()
                    editFilename(function(message) result(true, message) end)
                end }
            end
        end
        if (data.source == "local" or (data.shallow and book.file)) and not book.cloud_loaded then
            rows[#rows + 1] = { text = "读取这本书的云端记录", short_text = "读取云端", icon = "wifi", callback = function()
                if page.cancel_book or page.closing or page.suspended or Home.instance ~= page or not Life.active() then return end
                local original = checkedFile(book)
                if not original then return end
                local id = original.id
                local progress = InfoMessage:new{ text = "正在读取云端同步记录。", timeout = 95 }
                UIManager:show(progress)
                local cancel, finished
                local function close()
                    finished, page.cancel_book = true, nil
                    UIManager:close(progress)
                end
                page.cancel_book = function()
                    if finished then return end
                    close()
                    if cancel then cancel() end
                end
                cancel = Library.scan(plugin, function(ok, records, _, _, _, cancelled)
                    if finished then return end
                    close()
                    if cancelled or Home.instance ~= page or page.suspended or page.closing then return end
                    if not ok then UIManager:show(InfoMessage:new{ text = records, timeout = 6 }); return end
                    if not checkedFile(original) then return end
                    book.id, book.cloud_loaded, book.cloud_records = id, true, {}
                    for _, row in ipairs(records) do
                        if row.book_id == id then table.insert(book.cloud_records, row) end
                    end
                    UIManager:close(page.book_menu)
                    showLibraryBook(book)
                end, { delay = 0.01, book_id = id, is_current = function()
                    return Home.instance == page and not page.closing and not page.suspended and not finished
                end })
            end }
        end
        if book.remote then
            rows[#rows + 1] = { text = "WebDAV 文件 · " .. book.remote.path, dim = true }
        end
        local record_actions, showUnified, record_viewer = {}, nil, nil
        local function deletedRecord(row, source)
            for i = #source, 1, -1 do if source[i] == row then table.remove(source, i) end end
            for i = #record_actions, 1, -1 do
                if record_actions[i].row == row then table.remove(record_actions, i) end
            end
            if record_viewer then UIManager:close(record_viewer); record_viewer = nil end
            showUnified()
        end
        for _, row in ipairs(book.local_records or {}) do
            record_actions[#record_actions + 1] = {
                row = row, location = "本机缓存",
                text = "删除本机缓存 · " .. row.record.source .. " · " .. History.format_time(row.record)
                    .. "\n" .. row.record.text,
                short_text = "本机 · " .. History.format_time(row.record), icon = "appbar.navigation",
                callback = function()
                    local confirm
                    confirm = ConfirmBox:new{
                        text = "仅删除选中的这条本地缓存？\n\n" .. row.record.source .. " · " .. History.format_time(row.record)
                            .. "\n" .. row.record.text .. "\n\n其他记录和云端内容不变。",
                        ok_text = "删除此条",
                        ok_callback = function()
                            UIManager:close(confirm)
                             if Library.delete_local(row) then
                                 deletedRecord(row, book.local_records)
                                UIManager:show(InfoMessage:new{ text = "已删除这条本地缓存。", timeout = 4 })
                            else UIManager:show(InfoMessage:new{ text = "本地缓存已变化，未删除。", timeout = 5 }) end
                        end,
                    }
                    UIManager:show(confirm)
                end,
            }
        end
        for _, row in ipairs(book.cloud_records or {}) do
            record_actions[#record_actions + 1] = {
                row = row, location = "云端记录",
                text = "删除云端记录 · " .. row.record.source .. " · " .. History.format_time(row.record)
                    .. (percentage(row.record) and (" · " .. percentage(row.record)) or "")
                    .. "\n" .. row.record.text,
                short_text = "云端 · " .. History.format_time(row.record), icon = "wifi",
                callback = function()
                    local confirm
                    confirm = ConfirmBox:new{
                        text = "仅删除选中的这条云端记录？\n\n" .. row.record.source .. " · " .. History.format_time(row.record)
                            .. "\n" .. row.record.text .. "\n\n本地缓存和其他云端记录不变。",
                        ok_text = "删除此条",
                        ok_callback = function()
                            UIManager:close(confirm)
                            local progress = InfoMessage:new{ text = "正在核验云端记录版本。", timeout = 95 }
                            UIManager:show(progress)
                            local epoch = Life.epoch
                            Library.delete_cloud(plugin, book, row, function(deleted, message)
                                UIManager:close(progress)
                                if not Life.active(epoch) or page.suspended or page.closing or Home.instance ~= page then return end
                                if deleted and Home.instance == page then deletedRecord(row, book.cloud_records) end
                                UIManager:show(InfoMessage:new{ text = message, timeout = deleted and 4 or 7 })
                            end)
                        end,
                    }
                    UIManager:show(confirm)
                end,
            }
        end
        showUnified = function()
            local items, latest = {}, "尚无本机阅读历史"
            for _, item in ipairs(require("readhistory").hist) do
                if item.file == book.file and type(item.time) == "number" then
                    latest = "最近阅读 · " .. History.format_time({ time = item.time })
                    break
                end
            end
            for _, action in ipairs(record_actions) do
                local row, r = action.row, action.row.record
                local entry = {
                    meta = action.location .. " · " .. metadata(r) .. (percentage(r) and " · " .. percentage(r) or ""),
                    chapter = r.chapter and r.chapter ~= "" and r.chapter or "章节未记录",
                    excerpt = r.excerpt and r.excerpt ~= "" and r.excerpt or History.anchorText(r.text, r.anchor_skip) or "暂无正文摘要",
                    time = tonumber(r.time) or tonumber(r.observed_at) or 0,
                }
                if entry.time ~= entry.time or math.abs(entry.time) == math.huge then entry.time = 0 end
                entry.callback = function(list)
                    UIManager:close(list)
                    local viewer
                    local buttons = {}
                    if book.file then buttons[#buttons + 1] = { text = "前往此处", callback = function()
                        UIManager:close(viewer)
                        openBook({ file = book.file, id = book.id, size = book.size, modification = book.modification,
                            book_id = row.book_id or book.id }, r)
                    end } end
                    buttons[#buttons + 1] = { text = "删除此条", callback = function()
                        action.callback()
                    end }
                    buttons[#buttons + 1] = { text = "返回记录", callback = function() UIManager:close(viewer); showUnified() end }
                    viewer = Material.widget("textviewer"):new{
                        title = entry.chapter, text = entry.meta .. "\n\n" .. entry.excerpt
                            .. (r.excerpt and r.excerpt ~= "" and "\n\n同步锚点：" .. (r.text or "") or "")
                            .. (r.note and r.note ~= "" and "\n\n" .. r.note or ""),
                        buttons_table = { buttons },
                        close_callback = function() if Home.instance == page then showUnified() end end,
                    }
                    local native_close = viewer.onCloseWidget
                    function viewer:onCloseWidget()
                        if native_close then native_close(self) end
                        if record_viewer == self then record_viewer = nil end
                    end
                    record_viewer = viewer
                    UIManager:show(viewer)
                end
                items[#items + 1] = entry
            end
            table.sort(items, function(a, b) return a.time > b.time end)
            UIManager:show(Material.recordList{ title = "阅读记录", subtitle = Home.displayTitle(book.title) .. "\n" .. latest,
                items = items, back = function() if Home.instance == page then showLibraryBook(book) end end })
        end
        rows[#rows + 1] = { text = "阅读记录", icon = "appbar.navigation", callback = function()
            UIManager:close(page.book_menu)
            showUnified()
        end }
        local path = Library.bookPath(book)
        rows[#rows + 1] = { text = "文件属性", icon = "info", callback = function()
            local bytes, modified = Library.fileInfo(book)
            local ok, stamp = pcall(os.date, "%Y-%m-%d %H:%M", modified or 0)
            local lines = { book.title, "", "大小：" .. (Library.sizeLabel(bytes) or "未知"),
                "修改：" .. (modified and ok and stamp or "未知"), "", book.remote and "WebDAV 路径" or "本地路径", path }
            if book.remote and book.file then lines[#lines + 1] = "\n本地副本\n" .. book.file end
            UIManager:show(Material.widget("textviewer"):new{ title = "文件属性", text = table.concat(lines, "\n") })
        end }
        if data.query or library_options.mode == "all" then
            rows[#rows + 1] = { text = "所在目录", icon = "appbar.filebrowser", callback = function()
                UIManager:close(page.book_menu)
                goFolder(Library.parentFolder(path, data.root), book)
            end }
        end
        page.book_menu = Material.widget("menu"):new{
            title = Home.displayTitle(book.title) .. " · 书籍详情",
            item_table = rows, columns = 3, multilines_forced = true, items_max_lines = 3 }
        UIManager:show(page.book_menu)
    end
    -- 书库使用自己的书目和页数，不在每次翻页时逐条检查阅读历史文件。
    local all_books = view == "library" and {} or History.recent(require("readhistory").hist, function(file)
        return require("libs/libkoreader-lfs").attributes(file, "mode") == "file"
    end, view == "reading" and 1 or math.huge)
    local books = {}
    local history_pages = math.max(1, math.ceil(math.max(0, #all_books - 1) / 3))
    if view == "history" then history_page = math.min(history_page, history_pages) end
    page.history_page, page.history_pages = history_page, history_pages
    if view == "history" then
        for i = 2 + (history_page - 1) * 3, math.min(#all_books, 1 + history_page * 3) do
            books[#books + 1] = all_books[i]
        end
    elseif all_books[1] then books[1] = all_books[1] end
    -- 无同步缓存的原生历史只给路径。只为当前展示的一至三本书补身份，不挂接旧版摘录。
    for _, book in ipairs(books) do
        if not book.book_id and #book.records == 0 then
            book.book_id = require("inkbridge_state").book_id(book.file)
        end
    end
    page.books = books
    local needs_preview = view == "reading" and require("inkbridge_home_preview").needed(books[1])
    local function refresh()
        local Sync = require("inkbridge_home_sync")
        if Sync.running then
            UIManager:show(InfoMessage:new{ text = "正在读取同步历史，请稍候。", timeout = 2 })
            return
        end
        local progress = InfoMessage:new{ text = "正在读取本页书籍的同步历史，不会跳转或修改云端。" }
        UIManager:show(progress)
        local completed = false
        local cancel = Sync.refresh(plugin, books, function(ok, message, cancelled)
            completed, page.cancel_refresh = true, nil
            UIManager:close(progress)
            if cancelled or Home.instance ~= page or page.closing or page.suspended then return end
            page:leave()
            Home.show(plugin, view, history_page)
            UIManager:show(InfoMessage:new{ text = message, timeout = ok and 5 or 8 })
        end)
        if not completed then page.cancel_refresh = cancel end
    end
    -- 正在阅读只展示一本；历史每页三本，均固定高度，不创建滚动视口。
    local switchView
    local function fillReadingQuarters(quarter)
        local b = books[1]
        local compact = quarter < px(190)
        local section = VerticalGroup:new{ align = "left" }
        section.record_rows = {}
        page.book_sections = { section }
        local title = b and Home.displayTitle(b.title) or "暂无正在阅读的书籍"
        local inset = px(profile.inset)
        local border = px(1)
        local inner_width = width - 2 * (inset + border)
        local inner_height = quarter - px(12) - 2 * (inset + border)
        local title_widget = text(title, compact and 22 or 25,
            { bold = true, lines = 1, line_height = 0.18, width = inner_width })
        local book_heading = VerticalGroup:new{ align = "left", gap(4),
            b and recordRow(title_widget, function() openBook(b) end) or title_widget,
        }
        if b then
            book_heading[#book_heading + 1] = spread(
                action("继续阅读  ›", function() openBook(b) end, { size = 13, padding = 4 }),
                action("同步记录 · " .. #b.records, function() showRecords(b) end, { size = 12, padding = 4 }), inner_width)
        else
            book_heading[#book_heading + 1] = text("从书库打开书籍后显示在这里", 12, { muted = true, lines = 1 })
        end
        local function recordCell(index, height)
            local r = b and b.records[index]
            local widget
            if r then
                local chapter = type(r.chapter) == "string" and r.chapter ~= "" and r.chapter
                    or (needs_preview and "正在整理章节与选段…" or "章节未记录")
                local lines = math.max(1, math.min(5, math.floor((height - px(50)) / px(compact and 20 or 22))))
                widget = recordRow(VerticalGroup:new{ align = "left", gap(6),
                    text(chapter, compact and 12 or 13,
                        { bold = true, lines = 1, line_height = 0.1, width = inner_width }),
                    gap(3), text(r.excerpt and r.excerpt ~= "" and r.excerpt or History.anchorText(r.text, r.anchor_skip),
                        compact and 15 or 17, { lines = lines, line_height = 0.2, width = inner_width }),
                    gap(3), text(metadata(r) .. (percentage(r) and " · " .. percentage(r) or ""),
                        compact and 10 or 11, { muted = true, lines = 1, line_height = 0.1, width = inner_width }),
                }, function() openBook(b, r) end)
            else
                if index == 1 then
                    widget = text("暂无同步记录", 14, { muted = true, lines = 1, width = inner_width })
                elseif index == 2 then
                    widget = action("浏览书库", function() openLibrary() end, { icon = "appbar.filebrowser", width = inner_width })
                else
                    widget = action("查看历史记录", function() switchView("history", 1) end,
                        { icon = "appbar.navigation", width = inner_width })
                end
            end
            local cell = CenterContainer:new{ dimen = Geom:new{ w = inner_width, h = height }, widget }
            section.record_rows[index] = cell
            return cell
        end
        local heading_height = book_heading:getSize().h
        local part_two = VerticalGroup:new{ align = "left", book_heading,
            recordCell(1, math.max(px(36), inner_height - heading_height)) }
        local older_height = math.floor((inner_height - px(12)) / 2)
        local part_three = VerticalGroup:new{ align = "left",
            recordCell(2, older_height), gap(12), recordCell(3, older_height) }
        local second = TopContainer:new{ dimen = Geom:new{ w = width, h = quarter },
            Material.card(TopContainer:new{ dimen = Geom:new{ w = inner_width, h = inner_height }, part_two },
                { padding = profile.inset, outline = true }) }
        local third = TopContainer:new{ dimen = Geom:new{ w = width, h = quarter },
            Material.card(TopContainer:new{ dimen = Geom:new{ w = inner_width, h = inner_height }, part_three },
                { padding = profile.inset, outline = true }) }
        section[#section + 1], section[#section + 2] = second, third
        section:resetLayout()
        content[#content + 1] = section
        return second, third
    end

    local function fillHistory(body_height)
        page.book_sections = {}
        local count = view == "history" and math.max(1, #books) or 1
        local section_height = math.floor(body_height / count)
        local compact = H < px(800)
        for index = 1, count do
            local b = books[index]
            local section = VerticalGroup:new{ align = "left" }
            local title = b and b.title or (view == "history" and "暂无其他阅读书籍" or "暂无正在阅读的书籍")
            -- 使用当前路径的文件名，重命名后立即生效；EPUB 内部标题可能仍是旧名。
            local title_widget = text(b and Home.displayTitle(title) or title, compact and 18 or 21,
                { bold = true, lines = 1, line_height = 0.18 })
            section[#section + 1] = gap(4)
            section[#section + 1] = b and recordRow(title_widget, function() openBook(b) end) or title_widget
            if b then
                section[#section + 1] = spread(
                    action("继续阅读  ›", function() openBook(b) end, { size = 13, padding = 2 }),
                    action(view == "history" and "管理书籍" or "同步记录 · " .. #b.records,
                        function() if view == "history" then manageBook(b) else showRecords(b) end end,
                        { size = 12, padding = 2 }))
            else
                section[#section + 1] = text("从书库打开书籍后显示在这里", 12, { muted = true, lines = 1 })
            end
            local row_height = math.floor((section_height - section:getSize().h - px(6)) / 3)
            section.record_rows = {}
            for record_index = 1, 3 do
                local r = b and b.records[record_index]
                local row_content
                if r then
                    local lines = view == "reading" and math.max(1, math.min(6, math.floor((row_height - px(28)) / px(24))))
                        or (row_height >= px(64) and 2 or 1)
                    row_content = VerticalGroup:new{ align = "left",
                        text(History.anchorText(r.text, r.anchor_skip), compact and 15 or 17, { lines = lines, line_height = 0.18 }),
                        text(metadata(r) .. (percentage(r) and " · " .. percentage(r) or ""),
                            compact and 10 or 11, { muted = true, lines = 1, line_height = 0.1 }),
                    }
                    row_content = recordRow(row_content, function() openBook(b, r) end)
                else
                    row_content = text("暂无同步记录", compact and 14 or 16,
                        { muted = true, lines = 1, line_height = 0.18 })
                end
                local cell = CenterContainer:new{
                    dimen = Geom:new{ w = content_width, h = row_height }, row_content,
                }
                section.record_rows[record_index] = cell
                section[#section + 1] = cell
            end
            -- 标题高度曾用于分配记录行高，补齐三行后必须丢弃原生布局缓存。
            section:resetLayout()
            local slot = VerticalGroup:new{ align = "left",
                LeftContainer:new{ dimen = Geom:new{ w = content_width, h = section_height - px(1) }, section },
                rule(false),
            }
            page.book_sections[index] = section
            content[#content + 1] = slot
        end
    end

    local function layoutSettings()
        page:stopClock()
        local function apply(density, order, update_list)
            Home.setLayout(density, order)
            if update_list then Library.setViewOption("density", density) end
            page:leave()
            Home.show(plugin, view, history_page, library_data)
        end
        local labels = { clock = "时间与日期", latest = "最近阅读", older = "较早记录" }
        local dialog
        local rows = {}
        for _, choice in ipairs({ { "compact", "紧凑" }, { "normal", "标准" }, { "large", "宽松" } }) do
            local density = choice[1]
            rows[#rows + 1] = {{ text = choice[2], selected = layout.density == density,
                callback = function() UIManager:close(dialog); apply(density, layout.order, true) end }}
        end
        for index = 1, #layout.order - 1 do
            local position = index
            rows[#rows + 1] = {{ text = labels[layout.order[index + 1]] .. "上移", icon = "chevron.up",
                callback = function()
                    local order = { unpack(layout.order) }
                    order[position], order[position + 1] = order[position + 1], order[position]
                    UIManager:close(dialog)
                    apply(layout.density, order)
                end }}
        end
        rows[#rows + 1] = {{ text = "恢复默认", callback = function()
            UIManager:close(dialog); apply("normal", { "clock", "latest", "older" }, true)
        end }}
        rows[#rows + 1] = {{ text = "返回", callback = function() UIManager:close(dialog) end }}
        dialog = ButtonDialog:new{ title = "界面布局", list = true, buttons = rows,
            subtitle = "密度应用于首页和书库；模块顺序仅应用于首页。" }
        local original_close = dialog.onCloseWidget
        function dialog:onCloseWidget()
            if original_close then original_close(self) end
            if Home.instance == page then page.tick() end
        end
        UIManager:show(dialog)
    end
    local function webAdmin()
        plugin:web_admin(function()
            if Home.instance == page and view == "library" and library_data.source == "local" then
                openLibrary("local")
            end
        end)
    end
    local function settings()
        page:stopClock()
        local dialog
        local function submenu(title, icon, items)
            return { text = title, icon = icon, callback = function()
                UIManager:close(dialog)
                page:stopClock()
                Material.showMenu(title, items, function()
                    if Home.instance == page then settings() end
                end)
            end }
        end
        dialog = ButtonDialog:new{
            title = "墨桥设置", list = true,
            buttons = {
                {{ text = "文件管理器", callback = function()
                    UIManager:close(dialog)
                    page:leave()
                    local FileManager = require("apps/filemanager/filemanager")
                    if not FileManager.instance then FileManager:showFiles() end
                end }},
                {{ text = (G_reader_settings:readSetting(Home.AUTO) and "✓ " or "") .. "启动／关书后进入首页",
                    setting_text = "启动／关书后进入首页", icon = "home", checked_func = function() return G_reader_settings:readSetting(Home.AUTO) end,
                    callback = function()
                        Home.setAuto(not G_reader_settings:readSetting(Home.AUTO))
                        UIManager:close(dialog)
                        page.tick()
                    end }},
                { submenu("同步设置", "wifi", function() return plugin:_sync_menu() end) },
                {{ text = "界面布局", icon = "appbar.pageview", callback = function()
                    UIManager:close(dialog); layoutSettings()
                end }},
                { submenu("阅读显示", "book.opened", function() return plugin:_display_menu() end) },
                {{ text = "检查更新", icon = "cre.render.reload", callback = function()
                    UIManager:close(dialog)
                    plugin:check_update()
                end }},
                { submenu("更新设置", "appbar.tools", function() return plugin:_about_menu(true) end) },
                {{ text = "Web 后台", icon = "wifi", callback = function()
                    UIManager:close(dialog); webAdmin()
                end }},
                {{ text = "使用说明", callback = function()
                    UIManager:show(InfoMessage:new{ text = "书库默认读取本地文件夹，可在顶部切换 WebDAV；两种目录分别保存。扫描含最多五层子目录，本地浏览无需联网。点击书名直接阅读，点击记录查看书籍详情；云端记录需手动读取，删除只针对选中的单条记录。\n正在阅读页提供最近一本书的快捷入口。\n静读天下仅保留当前进度，未采集的历史无法凭空恢复。点击摘录需全文唯一命中并确认。" })
                end }},
                {{ text = "关闭", callback = function() UIManager:close(dialog); page.tick() end }},
            },
        }
        -- 用物理返回键关闭对话框时也恢复时钟；重复调度先取消旧定时器。
        local original_close = dialog.onCloseWidget
        function dialog:onCloseWidget()
            if original_close then original_close(self) end
            if Home.instance == page then page.tick() end
        end
        UIManager:show(dialog)
    end
    switchView = function(target, number)
        if view == target and (target ~= "history" or number == history_page) then return true end
        page:leave()
        Home.show(plugin, target, number)
        return true
    end
    -- 常驻导航始终四等分；翻页放进已有页头，不占书目行高。
    local nav = HorizontalGroup:new{ align = "center" }
    page.tabs = {}
    local function tab(key, label, callback)
        local w = math.floor((#nav + 1) * width / 4) - math.floor(#nav * width / 4)
        local item = action(label, callback, { width = w, size = w < px(60) and 12 or 14,
            selected = view == key })
        page.tabs[key] = item
        nav[#nav + 1] = item
    end
    tab("reading", "阅读", function() switchView("reading") end)
    tab("library", "书库", function() if view ~= "library" then openLibrary() end end)
    tab("history", "历史", function() if view ~= "history" then switchView("history", 1) end end)
    tab("settings", "设置", settings)
    page.navigation = nav
    page.layout_metrics = { padding = pad, width = width, navigation_height = button_height,
        navigation_y = H - bottom_pad - button_height, button_height = button_height, density = layout.density }
    local function turnPage(delta)
        if Home.instance ~= page then return end
        local pages = view == "library" and page.library_pages or history_pages
        local number = math.max(1, math.min(pages, history_page + delta))
        if number == history_page then return end
        page:leave()
        Home.show(plugin, view, number, library_data, page_list)
    end
    local pager, pager_width = nil, 0
    if view ~= "reading" then
        page.ges_events = { TurnBooks = { GestureRange:new{ ges = "swipe", range = page.dimen } } }
        function page:onTurnBooks(args, ges)
            -- InputContainer 先传 gsseq.args，再传手势；兼容直接传手势的调用。
            ges = ges or args
            if type(ges) ~= "table" or Home.instance ~= self then return end
            if ges.direction ~= "west" and ges.direction ~= "east" then return end
            turnPage(ges.direction == "west" and 1 or -1)
            return true
        end
        pager_width = math.max(2 * button_height + px(56), math.min(math.floor(width * 0.42), px(192)))
        page.library_pager = text(history_page .. " / " .. history_pages, 12,
            { width = pager_width - 2 * button_height, lines = 1, align = "center" })
        local function arrow(icon, label, delta)
            local item = action("", function() turnPage(delta) end, { icon = icon, width = button_height })
            item.accessibility_label = label
            return item
        end
        pager = HorizontalGroup:new{ align = "center", arrow("chevron.left", "上一页", -1),
            page.library_pager, arrow("chevron.right", "下一页", 1) }
    end
    local function remoteCatalog(data, records, files)
        local bindings = Download.bindings(data.book_server, files, true)
        return Library.catalog(require("readhistory").hist, History.load().books, records,
            function(file) return require("libs/libkoreader-lfs").attributes(file, "mode") == "file" end,
            require("inkbridge_state").book_id, files, bindings)
    end
    if view == "library" then
        local data = library_data
        if data.source == "webdav" and data.book_server and not Library.same_target(data.book_server, Library.target(plugin)) then
            data = {source="webdav", loading=true, books={}, skipped=0}
            library_data, page.library_data, history_page = data, data, 1
        end
        data.root = data.root or (data.source == "local" and Library.localRoot(plugin)
            or data.source == "webdav" and (Library.target(plugin) or {}).url)
        if not data.root then data.loading = false end
        if data.loading and data.source == "local" and history_page == 1 then
            page.library_preview = takePreview(data, library_options)
        end
        data.folder_pages = data.folder_pages or {}
        if data.source == "webdav" and data.root then
            data.directory = data.directory or data.root:gsub("^/+", ""):gsub("/+$", "")
            data.shallow = library_options.mode == "folders" and not data.query
            local scope = data.shallow and data.directory or false
            data.cache = data.cache or {}
            if data.scan_scope ~= scope then
                data.scan_scope, data.loading, data.error, data.stopped = scope, true, nil, nil
                data.books, data.folders, data.skipped = {}, {}, 0
                for i, entry in ipairs(data.cache) do
                    if entry.path == scope then
                        data.books = remoteCatalog(data, {}, entry.books)
                        data.folders, data.loading = entry.folders, false
                        table.remove(data.cache, i)
                        data.cache[#data.cache+1] = entry
                        break
                    end
                end
            end
        end
        library_options.query = data.query
        -- 只有直接翻页传入上一页的列表。刷新、下载、搜索和重新进入均重新生成。
        local prev = previous_list
        if prev and not data.loading and prev.data == data and prev.books == data.books
                and prev.folders == data.folders and prev.root == data.root and prev.directory == data.directory
                and prev.query == data.query and prev.mode == library_options.mode and prev.sort == library_options.sort then
            library_entries, page_list = prev.entries, prev
        else
            library_entries, data.directory = Library.entries(data.books, data.folders, data.root, data.directory, library_options)
            if not data.loading then
                page_list = { data = data, books = data.books, folders = data.folders, root = data.root,
                    directory = data.directory, query = data.query, mode = library_options.mode,
                    sort = library_options.sort, entries = library_entries }
            end
        end
        local function sources()
            Material.showMenu("切换书库", {
                { text = "本地", icon = "appbar.filebrowser", selected = data.source == "local",
                    callback = function() if data.source ~= "local" then openLibrary("local") end end },
                { text = "WebDAV", icon = "wifi", selected = data.source == "webdav",
                    callback = function() if data.source ~= "webdav" then openLibrary("webdav") end end },
            })
        end
        local function changeMode(mode)
            if library_options.mode == mode and not data.query then return end
            Library.setViewOption("mode", mode)
            data.directory, data.query = nil, nil
            rebuildLibrary()
        end
        local function optionsMenu()
            local options = {
                { text = "文件夹", selected = library_options.mode == "folders", callback = function() changeMode("folders") end },
                { text = "全部书籍", selected = library_options.mode == "all", callback = function() changeMode("all") end },
                { text = "回到根目录", icon = "home", enabled = not data.loading and not not data.root,
                    callback = function() goFolder(nil) end },
                { text = "选择目录", icon = "appbar.filebrowser", callback = chooseLibraryFolder },
                { text = "界面布局", icon = "appbar.pageview", callback = layoutSettings },
                { text = "刷新书目", icon = "cre.render.reload", callback = function() openLibrary(data.source) end },
            }
            if data.loading and page.cancel_scan then
                options[#options + 1] = { text = "停止扫描", icon = "close", callback = function()
                    local cancel = page.cancel_scan
                    page.cancel_scan = nil
                    if cancel then cancel(true) end
                end }
            end
            if data.source == "local" and library_options.mode == "folders" and not data.query then
                options[#options + 1] = { text = "新建文件夹", icon = "appbar.filebrowser",
                    enabled = not data.loading and not data.error and not not data.root,
                    callback = function() libraryInput(true) end }
            end
            options[#options + 1] = { text = "Web 后台", icon = "wifi", callback = webAdmin }
            Material.showMenu("书库选项", options)
        end
        local tool_width = width >= px(420) and px(80) or px(56)
        local source_width = width - button_height - 2 * tool_width
        page.source_button = action(data.source == "local" and "本地书库 ▾" or "WebDAV ▾", sources,
            { width = source_width, size = 17, bold = true })
        page.options_button = action("⋮", optionsMenu, { width = button_height, size = 24 })
        page.options_button.accessibility_label = "书库选项"
        local tools = HorizontalGroup:new{ align = "center", page.source_button,
            Material.button{ text = "搜索", width = tool_width, height = button_height,
                enabled = not data.loading and not not data.root, show_parent = page, callback = function() libraryInput(false) end },
            action("排序", adjustLibraryList, { width = tool_width }), page.options_button }
        local trail = HorizontalGroup:new{ align = "center" }
        local show_pager = #library_entries > 0
        local trail_width = width - (show_pager and pager_width or 0)
        local function crumb(label, w, callback)
            trail[#trail + 1] = action(label, callback, { width = w, size = 13 })
        end
        if data.loading or data.error then
            local label = page.library_preview and "上次书目预览 · 正在核对…" or data.loading and "正在扫描…"
                or data.stopped and "已停止扫描，结果不完整" or data.error
            page.library_status = text(label, 13, { width = trail_width - px(80), lines = 1 })
            trail[1] = page.library_status
            crumb(data.loading and "停止" or "重试", px(80), function()
                if Home.instance ~= page then return end
                if not data.loading then openLibrary(data.source)
                elseif page.cancel_scan then page.cancel_scan(true) end
            end)
            page.scan_control = trail[#trail]
        elseif data.query then
            trail[1] = text("找到 " .. #library_entries .. " 项 · " .. data.query, 14,
                { width = trail_width - px(72), lines = 1 })
            crumb("清除", px(72), function() page:onHomeBack() end)
        elseif not data.root then
            crumb(data.source == "local" and "请选择本地书籍文件夹" or "请选择 WebDAV 书籍目录", trail_width, chooseLibraryFolder)
        else
            local status = #library_entries .. (library_options.mode == "all" and " 本" or " 项")
            if data.skipped > 0 then status = status .. " · 跳过 " .. data.skipped end
            local meter = math.min(math.floor(trail_width / 2), px(data.skipped > 0 and 130 or 72))
            local room = trail_width - meter
            if library_options.mode == "all" or Library.parentFolder(data.directory, data.root) == data.directory then
                trail[1] = text(library_options.mode == "all" and "全部书籍" or "根目录", 14,
                    { width = room, lines = 1, muted = true })
            else
                local parent = Library.parentFolder(data.directory, data.root)
                -- 窄屏优先保留上级入口，根目录仍可从书库选项进入。
                if room < px(152) then
                    local w = math.min(room, px(56))
                    crumb("上级", w, function() goFolder(parent) end)
                    room = room - w
                else
                    crumb("根目录 ›", px(76), function() goFolder(nil) end)
                    room = room - px(76)
                    if Library.parentFolder(parent, data.root) ~= parent then
                        local w = math.max(button_height, math.floor(room * 0.45))
                        crumb((parent:match("[^/]+$") or "上级") .. " ›", w, function() goFolder(parent) end)
                        room = room - w
                    end
                end
                if room > 0 then trail[#trail + 1] = text(data.directory:match("[^/]+$") or "", 14,
                    { width = room, lines = 1 }) end
            end
            page.library_status = text(status, 12, { width = meter, lines = 1, align = "right", muted = true })
            trail[#trail + 1] = page.library_status
        end
        if show_pager then trail[#trail + 1] = pager end
        page.breadcrumb = trail
        header = VerticalGroup:new{ align = "left", tools,
            LeftContainer:new{ dimen = Geom:new{ w = width, h = button_height }, trail }, rule(true) }
    else
        local right = math.floor((width - pager_width) / 2)
        local refresh_width = math.min(px(120), right)
        local tools = HorizontalGroup:new{ align = "center",
            text(view == "history" and "历史记录" or "正在阅读", 18,
                { bold = true, lines = 1, width = width - right - pager_width }) }
        if pager then tools[#tools + 1] = pager end
        if right > refresh_width then tools[#tools + 1] = HorizontalSpan:new{ width = right - refresh_width } end
        tools[#tools + 1] = action("刷新记录", refresh, { size = 13, width = refresh_width,
            icon = refresh_width >= px(112) and "cre.render.reload" or nil })
        header = VerticalGroup:new{ align = "left", tools, rule(true) }
    end
    local body_height = H - top_pad - bottom_pad - header:getSize().h - nav:getSize().h
    if view == "reading" then
        local header_height = math.min(px(profile.header - 48), math.floor(body_height / 4))
        local quarter = math.floor((body_height - header_height) / 2)
        clock_region = CenterContainer:new{ dimen = Geom:new{ w = width, h = header_height },
            HorizontalGroup:new{ align = "center",
                LeftContainer:new{ dimen = Geom:new{ w = width - date_width, h = clock:getSize().h }, clock },
                VerticalGroup:new{ align = "left", date_line, gap(5), weekday, gap(5), lunar_date } } }
        local second, third = fillReadingQuarters(quarter)
        page.home_regions = { clock_region, second, third }
        local regions = { clock = clock_region, latest = second, older = third }
        local ordered = VerticalGroup:new{ align = "left" }
        for _, key in ipairs(layout.order) do ordered[#ordered + 1] = regions[key] end
        content = ordered
        page.home_order = layout.order
        page.home_region_height = quarter
    elseif view == "library" then
        local data = library_data
        local row_height = library_options.density == "compact" and button_height + px(1)
            or px(library_options.density == "large" and 66 or 51)
        local count = math.max(1, math.floor(body_height / row_height))
        local pages = math.max(1, math.ceil(#library_entries / count))
        if data.shallow and data.loading and #library_entries == 0 then data.requested_page = history_page end
        if data.locate and not data.loading then
            for index, entry in ipairs(library_entries) do
                if entry.book == data.locate or (entry.book and data.shallow
                        and Library.bookPath(entry.book) == Library.bookPath(data.locate)) then
                    history_page = math.ceil(index / count); break
                end
            end
            data.locate = nil
        end
        history_page = math.min(history_page, pages)
        page.library_page, page.library_pages = history_page, pages
        page.library_pager:setText(history_page .. " / " .. pages)
        -- 页码宽度固定，更新文字后重新测量翻页控件。
        pager:resetLayout()
        page.history_page = history_page
        page.library_rows = {}
        page.library_capacity, page.library_row_height = count, row_height
        if data.save_preview then
            data.save_preview = nil
            if history_page == 1 then savePreview(data, library_options, library_entries, count) end
        end
        for i = 1, count do
            local entry = library_entries[(history_page - 1) * count + i]
            local book = entry and entry.book
            local row = VerticalGroup:new{ align = "left" }
            if page.library_preview then
                local item = page.library_preview[i]
                if not item then break end
                -- 核对完成前仅绘制文字，没有打开、删除、同步等触控入口。
                row[1] = LeftContainer:new{ dimen = Geom:new{ w = width, h = row_height - px(1) },
                    HorizontalGroup:new{ align = "center",
                        Material.icon(item.folder and "appbar.filebrowser" or "book.opened", 22),
                        HorizontalSpan:new{ width = px(12) },
                        text(item.folder and item.title or Home.displayTitle(item.title),
                            library_options.density == "large" and 18 or 16,
                            { muted = true, lines = 1, width = width - px(40) }) } }
            elseif entry and entry.is_folder then
                local function enterFolder()
                    goFolder(entry.path)
                end
                local detail = data.query and Library.folderLabel(entry.path, data.root)
                    or data.shallow and "" or (entry.count .. " 本")
                local detail_width = data.query and math.floor(width / 3) or px(84)
                row[1] = recordRow(LeftContainer:new{
                    dimen = Geom:new{ w = width, h = row_height - px(1) },
                    HorizontalGroup:new{ align = "center", Material.icon("appbar.filebrowser", 24),
                        HorizontalSpan:new{ width = px(10) },
                        text(entry.title, 16, { bold = true, lines = 1, width = width - detail_width - px(58) }),
                        text(detail, 12, { muted = true, lines = 1, align = "right", width = detail_width }),
                        Material.icon("chevron.right", 20) } }, enterFolder)
                page.library_rows[#page.library_rows + 1] = entry
            elseif book then
                -- 只补当前可见且尚未核对的本地行。翻页回来仍保留原身份，读取失败须刷新。
                if book.file and not book.id and not book.checked_id then
                    local ok, id = pcall(require("inkbridge_state").book_id, book.file)
                    book.id, book.checked_id = ok and id or nil, true
                end
                local filename, format = Home.libraryFilename(book.title)
                local downloadable = book.remote and not book.file
                local action_width = px(downloadable and 96 or 48)
                local across = data.query or library_options.mode == "all"
                local detail_width = across and math.floor((width - action_width) / 3) or px(60)
                local detail = across and Library.folderLabel(Library.parentFolder(entry.path, data.root), data.root) or format or ""
                local title = across and filename or Home.displayTitle(book.title)
                local body = HorizontalGroup:new{ align = "center", Material.icon("book.opened", 22),
                    HorizontalSpan:new{ width = px(12) },
                    text(title, library_options.density == "large" and 18 or 16,
                        { lines = 1, width = width - action_width - detail_width - px(40) }),
                    text(detail, 12, { muted = true, lines = 1, width = detail_width, align = "right" }) }
                local open = recordRow(LeftContainer:new{
                    dimen = Geom:new{ w = width - action_width, h = row_height - px(1) }, body }, function()
                        if book.file then openBook(book) else showLibraryBook(book) end
                    end)
                local overflow = Material.button{ text = "⋮", width = px(48), height = px(48), size = 26,
                    show_parent = page, callback = function() showLibraryBook(book) end }
                overflow.book_file, overflow.accessibility_label = book.file, "书籍操作"
                local actions = HorizontalGroup:new{ align = "center", open }
                if downloadable then
                    local download = Material.button{ text = "", icon = "move.down", width = px(48), height = px(48),
                        enabled = not data.loading, show_parent = page, callback = function() askDownload(book) end }
                    download.accessibility_label = "下载书籍"
                    actions[#actions + 1] = download
                    page.book_download = page.book_download or {}
                    page.book_download[#page.book_download + 1] = download
                end
                actions[#actions + 1] = overflow
                row[#row + 1] = actions
                page.book_overflow = page.book_overflow or {}
                page.book_overflow[#page.book_overflow + 1] = overflow
                page.library_rows[#page.library_rows + 1] = book
            elseif i == 1 then
                row[#row + 1] = gap(12)
                row[#row + 1] = text(data.error or (data.loading and "正在读取目录，请稍候。"
                    or not data.root and "点击「选择目录」设置书籍文件夹。"
                    or data.query and "没有匹配项，请更换关键词或清除搜索。"
                    or "此文件夹中暂无可阅读的书籍。"), 15, { lines = 3, muted = true })
                content[1] = row
                break
            else break end
            content[#content + 1] = VerticalGroup:new{ align = "left",
                LeftContainer:new{ dimen = Geom:new{ w = width, h = math.max(0, row_height - px(1)) }, row },
                rule(false),
            }
        end
    else fillHistory(body_height) end
    page.content = content
    page[1] = FrameContainer:new{ padding = pad, padding_top = top_pad, padding_bottom = bottom_pad, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{ align = "left",
            TopContainer:new{ dimen = Geom:new{ w = width, h = H - top_pad - bottom_pad - nav:getSize().h },
                VerticalGroup:new{ align = "left", header, content } }, nav },
    }
    UIManager:show(page)
    UIManager:setDirty(page, "ui")
    if view == "reading" then page.tick() end
    if view == "library" and library_data.loading then
        local data = library_data
        local function complete(ok, result, skipped, remote_books, remote_folders, cancelled)
            if Home.instance ~= page or page.closing or page.scan_suspended or not data.loading then return end
            page.cancel_scan = nil
            if cancelled then page:interruptRemote(); return end
            data.loading, data.skipped = false, skipped or 0
            if not ok then
                data.error = result
                data.stopped = result == "已停止扫描，结果不完整。"
                -- 本地失败的第五项是部分书目；已有列表优先，换目录时不复用。
                if data.source == "local" and #data.books == 0 and Library.localRoot(plugin) == data.root
                        and type(remote_folders) == "table" and #remote_folders > 0 then
                    data.books = Library.localCatalog(remote_folders, History.load().books, nil,
                        require("inkbridge_state").book_id, true)
                    data.folders = remote_books
                end
            elseif data.source == "local" then
                data.books = Library.localCatalog(result, History.load().books, nil, require("inkbridge_state").book_id, true)
                data.folders = remote_books
                data.save_preview = true
            else
                data.books = remoteCatalog(data, result, remote_books)
                if data.shallow then
                    Library.cacheFolder(data.cache, data.directory, remote_books, remote_folders)
                end
                data.folders = remote_folders
            end
            local requested_page = data.requested_page or page.library_page or 1
            data.requested_page = nil
            page:leave()
            Home.show(plugin, "library", requested_page, data)
        end
        local function progress(value)
            if Home.instance ~= page or page.closing or page.scan_suspended or not data.loading then return end
            -- 小目录往往在首秒内完成，避免在最终列表前紧接着刷一次进度条。
            local first_local = data.source == "local" and not data.progress
            data.progress = value
            if page.progress_tick then return end
            page.progress_tick = function()
                page.progress_tick = nil
                if Home.instance ~= page or page.scan_suspended or not data.loading then return end
                local latest = data.progress
                local label = string.format("扫描 %d 本 · %d 目录 · 跳过 %d", latest.books, latest.folders, latest.skipped)
                if page.library_preview then label = "预览 · " .. label end
                if label == page.library_status.text then return end
                page.library_status:setText(label)
                UIManager:setDirty(page, "ui", page.breadcrumb.dimen)
            end
            UIManager:scheduleIn(first_local and 0.8 or 0.5, page.progress_tick)
        end
        if data.source == "local" then
            page.restart_local_scan = openLibrary
            local job = data.initial_scan
            if job then
                data.initial_scan = nil
                job.owner, job.done, job.progress = page, complete, progress
                page.cancel_scan = job.cancel
                progress(job.first_progress)
                job.first_progress = nil
            else
                page.cancel_scan = Library.scanLocal(data.root, complete, { progress = progress,
                    is_current = function() return Home.instance == page and Library.localRoot(plugin) == data.root end })
            end
        else
            local target = Library.target(plugin)
            data.book_server = {}
            for key, value in pairs(target or {}) do data.book_server[key] = value end
            local client = Library.client(plugin, data.book_server)
            client.sync_server = plugin.server
            local options = {
                delay = 0.01, progress = progress,
                is_current = function() return Home.instance == page and
                    Library.same_target(data.book_server, Library.target(plugin)) end,
            }
            if data.shallow then
                page.cancel_scan = Library.scanFolder(client, data.directory, complete, options)
            else
                page.cancel_scan = Library.scan(client, complete, options)
            end
        end
    end
    if needs_preview then
        page.preview_running = true
        page.cancel_preview = require("inkbridge_home_preview").start(books[1], function(ok, previews, stamp)
            if Home.instance ~= page or page.closing or page.suspended then return end
            page.preview_running = false
            if ok then
                local saved, changed = pcall(History.storePreviews, books[1].file, books[1].book_id,
                    books[1].records, previews, stamp)
                -- 已发起切页时只存预览，重建首页会取消正在交接的首批扫描。
                if saved and changed and not page.opening_library then page:leave(); Home.show(plugin) end
            else page.preview_error = previews end
        end)
    end
end

return Home
