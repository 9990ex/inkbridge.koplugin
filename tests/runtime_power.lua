-- 由 runtime_power.py 装入独立 KO_HOME，仅使用合成书籍和回环 WebDAV。
local UI = require("ui/uimanager")
local Event = require("ui/event")
local P = require("ui/widget/container/widgetcontainer"):extend{ name = "ibpowerprobe" }
local root = assert(os.getenv("KO_HOME"))
local first_reader
local function mark(name, data)
    local f = assert(io.open(root .. "/" .. name, "w"))
    f:write(tostring(data)); f:close()
end
local function later(delay, fn)
    UI:scheduleIn(delay, function()
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then mark("failure", err); UI:quit(1) end
    end)
end

function P:init()
    local ui = self.ui
    local mode = os.getenv("IB_MODE")
    local reading = mode ~= "library"
    if reading ~= (ui.document ~= nil) then return end
    later(0.8, function()
        local p = assert(ui.inkbridge, "未加载墨桥")
        if mode == "library" then
            local title = "墨桥" .. p.version
            assert(p.fullname == title .. "; inkbridge " .. p.version, "宿主加载的名称或版本不符")
            local items = {}
            p:addToMainMenu(items)
            assert(items.inkbridge.text == title, "页签名不符")
            assert(p:_about_menu()[1].text == "检查更新 · v" .. p.version, "更新菜单版本不符")
            -- 仅生成页面，不启动传书监听。
            local page = require("inkbridge_pairing").page({}, {nonce = "test"})
            assert(page:find("<title>" .. title .. " · Web 后台</title>", 1, true), "网页标题不符")
        end
        local Life = require("inkbridge_lifecycle")
        -- 全新配置会显示这两条宿主提示。只在测试操作前关闭它们，保留插件产生的所有窗口。
        for i = #UI._window_stack, 1, -1 do
            local w = UI._window_stack[i].widget
            if w.text == "Book info cache database updated." or (type(w.text) == "string"
                    and w.text:find("Documents will be rendered in color on this device.", 1, true) == 1) then
                UI:close(w)
            end
        end
        assert(require("ui/network/manager"):isConnected(), "宿主未联网")
        assert(ui.cloudstorage.providers.webdav, "宿主 WebDAV 不可用")
        if reading then
            local entry = assert(p:_book_context(), "缺少阅读进度")
            if mode == "reopen" then
                if not first_reader then
                    first_reader = p
                    ui:reloadDocument()
                else
                    assert(first_reader ~= p and first_reader._pending_uploads and not next(first_reader._pending_uploads),
                        "普通关书上传未收尾，或未切换阅读器实例")
                    mark("success", "普通关书上传、重开同书限频")
                    UI:quit(0)
                end
                return
            end
            local event = mode == "exit" and "Exit" or "Restart"
            if mode == "pending" then
                p:_sync(entry, "upload")
                assert(next(p._pending_uploads), "未进入上传等待阶段")
            end
            local close = p.onCloseDocument
            p.onCloseDocument = function(self, ...)
                close(self, ...)
                assert(Life.exiting and not next(self._pending_uploads or {}), "退出期间重新上传")
                mark("success", (mode == "pending" and "待上传 → " or "") .. event .. " → CloseDocument")
            end
            UI:broadcastEvent(Event:new(event))
            if event == "Exit" then
                later(2, function()
                    local windows = {}
                    for _, frame in ipairs(UI._window_stack) do
                        local w = frame.widget
                        windows[#windows+1] = tostring(w.name) .. ": " .. tostring(w.text or w.title or w)
                    end
                    error("退出仍有窗口：" .. table.concat(windows, "; "))
                end)
            end
            return
        end
        local Home = require("inkbridge_home")
        local Lib = require("inkbridge_library")
        local Sync = require("inkbridge_home_sync")
        local file = root .. "/books/sample.txt"
        local id = assert(require("inkbridge_state").book_id(file))
        mark("bookid", id)
        Home.show(p)
        local page = assert(Home.instance)
        local function timers()
            local n = 0
            for _, t in ipairs(UI._task_queue) do if t.action == page.tick then n = n + 1 end end
            return n
        end
        assert(timers() == 1, "时钟数量异常")
        UI:broadcastEvent(Event:new("Suspend"))
        assert(Life.suspended and timers() == 0, "休眠没有停止时钟")
        UI:broadcastEvent(Event:new("Resume"))
        assert(Life.active() and timers() == 1, "恢复时钟异常")
        page.tabs.library.callback()
        later(0.7, function()
            local library = assert(Home.instance)
            assert(library.book_overflow, "未显示本地书库")
            library.book_overflow[1].callback()
            local read
            for _, row in ipairs(library.book_menu.item_table) do
                if row.short_text == "读取云端" then read = row.callback end
            end
            assert(read, "未找到单书查询")()
            read() -- 合并重复点击
            later(1.8, function()
                local book = library.library_rows[1]
                assert(book.cloud_loaded and #book.cloud_records == 1, "单书结果错误")
                local row = book.cloud_records[1]
                assert(row.book_id == id and row.etag == '"v1"' and row.server ~= p.server, "身份或版本丢失")
                UI:close(library.book_menu)
                library:leave()
                p.server.url = "/slow"
                local stopped = 0
                Sync.refresh(p, {{ file = file, title = "sample.txt" }}, function(_, _, cancelled)
                    assert(cancelled, "旧请求意外完成"); stopped = stopped + 1
                end)
                later(0.4, function()
                    assert(Sync.running, "未进入等待阶段")
                    UI:broadcastEvent(Event:new("Suspend"))
                    UI:broadcastEvent(Event:new("Resume"))
                    later(1.2, function()
                        assert(stopped == 1 and not Sync.running and not Lib.busy and not Home.instance, "任务或页面复活")
                        mark("success", "当前名称、菜单、网页标题、时钟、书库单书查询、在途休眠取消")
                        UI:quit(0)
                    end)
                end)
            end)
        end)
    end)
end
return P
