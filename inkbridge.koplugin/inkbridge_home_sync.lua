-- 首页手动只读补全：只取本页最多三本，每本最多六份墨桥载荷和一份 Moon+ 当前位置。
-- 不打开阅读器，不调用跳转、上传、清理或 Cloud:sync；关闭页面后也不强制重开。
local Sync = {}

function Sync.refresh(plugin, books, callback)
    local UI = require("ui/uimanager")
    if Sync.running then callback(false, "正在读取同步历史，请稍候。") return end
    if not plugin.server or plugin.server.type ~= "webdav" then
        callback(false, "尚未配置墨桥 WebDAV 目录，请先进入设置。") return
    end
    local target_server = {}
    for key, value in pairs(plugin.server) do target_server[key] = value end
    local client = setmetatable({ server = target_server }, { __index = plugin })
    local function target_unchanged()
        local current = plugin.server
        if type(current) ~= "table" then return false end
        for key, value in pairs(target_server) do
            if current[key] ~= value then return false end
        end
        for key in pairs(current) do
            if target_server[key] == nil then return false end
        end
        return true
    end
    local Network = require("ui/network/manager")
    if not Network:isConnected() then
        callback(false, "当前离线，未读取云端；已有缓存仍保留。") return
    end
    local History = require("inkbridge_home_history")
    local State = require("inkbridge_state")
    local WebDAV = require("inkbridge_webdav")
    local Moon = require("inkbridge_moon")
    local Moonsync = require("inkbridge_moonsync")
    local active, count, issues = true, 0, {}
    Sync.running = true
    local watchdog
    local function finish(ok, message)
        if not active then return end
        active = false
        Sync.running = nil
        UI:unschedule(watchdog)
        callback(ok, message or (string.format("已读取 %d 条真实同步正文。", count)
            .. (#issues > 0 and ("\n部分来源未取到：" .. table.concat(issues, "；")) or "")))
    end
    watchdog = function() finish(false, "读取超时，已完成的记录保留；请检查网络后重试。") end
    UI:scheduleIn(60, watchdog)
    local function defer(fn)
        UI:nextTick(function()
            if not active then return end
            if not target_unchanged() then finish(false, "WebDAV 目标已变化，已停止读取；已有缓存保留。") return end
            if not Network:isConnected() then finish(false, "网络已断开，已读取的记录保留。") return end
            local ok = pcall(fn)
            if not ok then finish(false, "读取失败，已有记录保留；请检查同步配置后重试。") end
        end)
    end
    local function save(book, id, entry, source, note)
        if not active then return end
        local ok, added = pcall(History.add, book.file, entry, source, os.time(), id, note)
        if ok and added then count = count + 1
        elseif not ok then issues[#issues + 1] = book.title .. "（本地缓存保存失败）" end
    end
    local index = 0
    local next_book
    next_book = function()
        index = index + 1
        if index > math.min(#books, 3) then finish(true) return end
        local book = books[index]
        local id = State.book_id(book.file) -- 校验完整身份，不只凭文件名或短哈希入库。
        if not id then
            issues[#issues + 1] = book.title .. "（原书身份无法核对）"
            defer(next_book) return
        end
        local function moon_position()
            -- 独立只读上下文；不能给真实 FileManager 临时塞 document。
            local proxy = { server = target_server, ui = { document = { file = book.file } } }
            local body = Moonsync.fetch_po(proxy)
            local po = body and Moon.parse(body)
            if po then return Moonsync.position_from_po(book.file, po) end
        end
        local function read_moon()
            local ok, location, err = pcall(moon_position)
            if not ok then location, err = nil, "读取失败" end
            if location and location.snippet then
                save(book, id, { text_anchor = location.snippet,
                    character_percent = location.character_percent }, "静读天下", location.anchor_note)
            else
                issues[#issues + 1] = book.title .. "（静读天下：" .. tostring(err or "无可还原位置") .. "）"
            end
            defer(next_book)
        end
        WebDAV.list_history(client, id:sub(1, 8), function(ok, entries)
            if not active then return end
            if not target_unchanged() then finish(false, "WebDAV 目标已变化，已停止读取；已有缓存保留。") return end
            if not ok or type(entries) ~= "table" then
                issues[#issues + 1] = book.title .. "（墨桥历史未取到）"
                defer(read_moon) return
            end
            local item_index = 0
            local seen = {}
            local function read_entry()
                item_index = item_index + 1
                local item = entries[item_index]
                if item_index > 6 or not item then defer(read_moon) return end
                WebDAV.download(client, item.url, function(download_ok, remote)
                    if not active then return end
                    if not target_unchanged() then finish(false, "WebDAV 目标已变化，已停止读取；已有缓存保留。") return end
                    if download_ok and type(remote) == "table" and remote.book_id == id then
                        local source = "墨桥 · " .. tostring(remote.device_label or "远端")
                        local key = source .. "\n" .. tostring(remote.text_anchor or "")
                        if not seen[key] then
                            seen[key] = true
                            save(book, id, remote, source)
                        end
                    elseif download_ok and type(remote) == "table" and remote.book_id ~= id then
                        issues[#issues + 1] = book.title .. "（异书历史已拒绝）"
                    elseif not download_ok then
                        issues[#issues + 1] = book.title .. "（一份墨桥历史读取失败）"
                    end
                    defer(read_entry)
                end)
            end
            defer(read_entry)
        end)
    end
    defer(next_book)
end

function Sync.delete_book_remote(plugin, book, callback)
    callback = type(callback) == "function" and callback or function() end
    if Sync.deleting or Sync.running then callback(false, "墨桥正在执行其他同步操作，请稍候。") return end
    if type(book) ~= "table" or type(book.file) ~= "string" or book.file == "" then
        callback(false, "书籍信息无效，未删除云端记录。")
        return
    end
    local State = require("inkbridge_state")
    local ok_id, book_id = pcall(State.book_id, book.file)
    if not ok_id or type(book_id) ~= "string" or #book_id ~= 32 or book_id:find("[^%x]") then
        callback(false, "无法核对书籍内容身份，未删除云端记录。")
        return
    end
    if book.book_id and book.book_id ~= book_id then
        callback(false, "本机书籍内容已变化，请先刷新历史；未删除云端记录。")
        return
    end
    if type(plugin.server) ~= "table" or plugin.server.type ~= "webdav" then
        callback(false, "WebDAV 书库目标无效，未删除云端记录。")
        return
    end
    local target_server = {}
    for key, value in pairs(plugin.server) do target_server[key] = value end
    local client = setmetatable({ server = target_server }, { __index = plugin })
    local Network = require("ui/network/manager")
    if not Network:isConnected() then callback(false, "当前离线，未删除云端记录。") return end
    Sync.deleting = true
    local active = true
    local UI = require("ui/uimanager")
    local watchdog
    local function finish(ok, message)
        if not active then return end
        active = false
        Sync.deleting = nil
        UI:unschedule(watchdog)
        callback(ok, message)
    end
    local function target_unchanged()
        if not active then return false end
        local current = plugin.server
        local same = type(current) == "table"
        if same then
            for key, value in pairs(target_server) do
                if current[key] ~= value then same = false; break end
            end
        end
        if same then
            for key in pairs(current) do
                if target_server[key] == nil then same = false; break end
            end
        end
        if not same then
            finish(false, "WebDAV 目标已变化，请刷新后重试；未继续删除。")
            return false
        end
        return true
    end
    watchdog = function()
        finish(false, "云端操作超时，结果需刷新核对；本地状态未修改。")
    end
    UI:scheduleIn(60, watchdog)
    local WebDAV = require("inkbridge_webdav")
    local list_callback_called = false
    local function on_listed(ok, entries)
        if not active or list_callback_called then return end
        list_callback_called = true
        if not target_unchanged() then return end
        if not ok or type(entries) ~= "table" then
            finish(false, "无法核对云端文件，未删除。")
            return
        end
        local matches, index, deleted = {}, 0, 0
        local function delete_next()
            if not target_unchanged() then return end
            index = index + 1
            local target = matches[index]
            if not target then
                finish(true, deleted == 0 and "云端没有这本书的墨桥历史记录。"
                    or ("已删除 " .. deleted .. " 条云端记录；本地历史和缓存保留。"))
                return
            end
            local delete_callback_called = false
            local function on_deleted(delete_ok)
                if not active or delete_callback_called then return end
                delete_callback_called = true
                if not delete_ok then
                    finish(false, deleted > 0 and ("云端删除中断，已删除 " .. deleted .. " 条；本地状态保留。")
                        or "云端删除失败；本地状态保留。")
                    return
                end
                deleted = deleted + 1
                UI:nextTick(delete_next)
            end
            local called, call_err = pcall(WebDAV.delete_file, client, target.item.url,
                on_deleted, target.etag)
            if not called then on_deleted(false, call_err) end
        end
        local function verify_next()
            if not target_unchanged() then return end
            index = index + 1
            local item = entries[index]
            if not item then
                index = 0
                UI:nextTick(delete_next)
                return
            end
            local download_callback_called = false
            local function on_downloaded(download_ok, remote, err, etag)
                if not active or download_callback_called then return end
                download_callback_called = true
                if not target_unchanged() then return end
                if not download_ok then
                    finish(false, "云端记录预检失败，未执行删除：" .. tostring(err or "读取失败"))
                    return
                end
                if remote and remote.book_id == book_id then
                    if not WebDAV.strong_etag(etag) then
                        finish(false, "服务器未提供强 ETag，无法安全删除；未执行删除。")
                        return
                    end
                    matches[#matches + 1] = { item = item, etag = etag }
                end
                UI:nextTick(verify_next)
            end
            local called, call_err = pcall(WebDAV.download, client, item.url, on_downloaded)
            if not called then
                finish(false, "云端记录预检异常，未继续删除：" .. tostring(call_err))
            end
        end
        index = 0
        UI:nextTick(verify_next)
    end
    local called, call_err = pcall(WebDAV.list_history, client, book_id:sub(1, 8), on_listed)
    if not called then finish(false, "无法列出云端记录：" .. tostring(call_err)) end
end

return Sync
