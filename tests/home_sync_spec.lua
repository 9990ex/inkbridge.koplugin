-- 首页补全必须纯读；不打开书籍，不改云端，不按短哈希混入异书。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(label, ok)
    if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. label) end
end
local values, queue, timers, online, calls, results
local lists, payloads, moons, positions, identity, delete_count, delete_ok, deleted_paths, etags, delete_etags
local BOOK_A_ID = string.rep("a", 32)
local BOOK_OTHER_ID = string.rep("b", 32)
G_reader_settings = {
    readSetting = function(_, k) return values[k] end,
    saveSetting = function(_, k, v) values[k] = v end,
}
local UI = {
    nextTick = function(_, fn) queue[#queue + 1] = fn end,
    scheduleIn = function(_, _, fn) timers[fn] = true end,
    unschedule = function(_, fn) timers[fn] = nil end,
}
package.preload["ui/uimanager"] = function() return UI end
package.preload["ui/network/manager"] = function() return { isConnected = function() return online end } end
package.preload.inkbridge_state = function() return { book_id = function(file)
    if identity == "throw" then error("bad file") end
    if identity == "missing" then return nil end
    if identity == "invalid" then return "not-a-book-hash" end
    return file == "book-a" and BOOK_A_ID or BOOK_OTHER_ID
end } end
local downloader
package.preload.inkbridge_webdav = function() return {
    strong_etag = function(value)
        return type(value) == "string" and value:sub(1, 1) == '"' and value:sub(-1) == '"'
    end,
    list_history = function(plugin, prefix, cb)
        calls.list = calls.list + 1
        calls.prefixes[#calls.prefixes + 1] = prefix
        if lists == "throw" then error("provider error") end
        cb(lists ~= false, lists or nil)
    end,
    download = function(plugin, path, cb)
        calls.download = calls.download + 1
        if downloader then return downloader(path, cb) end
        cb(payloads[path] ~= false, payloads[path], nil, etags[path] or '"version-1"')
    end,
    delete_file = function(plugin, path, cb, etag)
        delete_count = delete_count + 1
        deleted_paths[#deleted_paths + 1] = path
        delete_etags[#delete_etags + 1] = etag
        cb(delete_ok and etag == (etags[path] or '"version-1"'), "server refused or ETag changed")
    end,
    upload = function() error("首页绝不允许上传") end,
    confirm_jump = function() error("首页刷新绝不允许跳转") end,
} end
package.preload.inkbridge_moon = function() return { parse = function(body) return body ~= "bad" and { raw = body } or nil end } end
package.preload.inkbridge_moonsync = function() return {
    prepare_metrics = function(_, _, done) done() end,
    fetch_po = function(proxy)
        calls.moon = calls.moon + 1
        check("Moon独立上下文不借用文件管理器", proxy.ui ~= calls.real_ui and proxy.ui.document.file ~= nil)
        if moons == "throw" then error("Moon provider error") end
        return moons
    end,
    position_from_po = function(file, po)
        calls.map = calls.map + 1
        return positions
    end,
} end
local History = require("inkbridge_home_history")
local Sync = require("inkbridge_home_sync")
local plugin, books
local function reset()
    values, queue, timers, results = {}, {}, {}, {}
    online, lists, payloads, moons, positions, identity = true, {}, {}, nil, nil, nil
    delete_count, delete_ok, deleted_paths, etags, delete_etags = 0, true, {}, {}, {}
    calls = { list = 0, download = 0, moon = 0, map = 0, prefixes = {} }
    downloader = nil
    plugin = { server = { type = "webdav" }, ui = { untouched = true } }
    calls.real_ui = plugin.ui
    books = { { file = "book-a", title = "A" } }
end
local function refresh()
    Sync.refresh(plugin, books, function(ok, message) results[#results + 1] = { ok = ok, message = message } end)
end
local function drain(limit)
    local n = 0
    while #queue > 0 do
        n = n + 1; assert(n < (limit or 150), "异步队列不能无限循环")
        table.remove(queue, 1)()
    end
end
local function record(text, id, time)
    return { text_anchor = text, book_id = id or BOOK_A_ID, updated_at = time or 100, device_label = "Kindle" }
end
reset(); plugin.server = nil; refresh()
check("无配置不联网", calls.list == 0 and #results == 1 and not results[1].ok)
reset(); online = false; refresh()
check("离线不联网", calls.list == 0 and #results == 1 and not results[1].ok)
check("离线不生成伪历史", #History.load().books == 0)
reset(); refresh()
check("延迟读取不阻塞页面构建", calls.list == 0 and #queue == 1)
check("刷新期间有防重入锁", Sync.running == true)
refresh()
check("重复点击不会并行读取", #results == 1 and not results[1].ok and #queue == 1)
drain()
check("空云端仍明确完成", #results == 2 and results[2].ok)
check("完成取消超时和锁", next(timers) == nil and not Sync.running)
check("空数据不伪造正文", #History.load().books == 0)
do
    local life = require("inkbridge_lifecycle")
    for _, reason in ipairs({"休眠", "断网", "关页"}) do
        reset(); lists = {{url="a"},{url="b"}}
        local late, cancelled
        downloader = function(_, cb) late = cb end
        local cancel = Sync.refresh(plugin, books, function(_, _, stopped) cancelled = stopped end)
        drain()
        if reason == "关页" then cancel() else
            life.suspended = reason == "休眠"; life.invalidate(); life.suspended = false
        end
        late(false); late(true, record("过期正文")); drain()
        check(reason.."后失败不续排、成功不入库且解锁", cancelled and calls.download == 1 and calls.moon == 0
            and not Sync.running and not next(timers) and #History.load().books == 0)
    end
end

do
    local ms, done, alive = require("inkbridge_moonsync")
    local prepare = ms.prepare_metrics
    ms.prepare_metrics = function(_, active, cb) done, alive = cb, active end
    reset(); moons = "ok"; refresh(); drain()
    check("首页补全等待统计，不阻塞其余任务", alive() and calls.map == 0 and #results == 0)
    local timeout = next(timers); timeout(); done(); drain()
    check("首页统计完成过晚不再次映射和入库", not alive() and #results == 1 and calls.map == 0 and not Sync.running)
    reset(); moons = "ok"; refresh(); drain(); identity = "missing"; done(); drain()
    check("统计后缺失原书身份不再映射", calls.map == 0 and not Sync.running)
    reset(); moons = "ok"; refresh(); drain(); plugin.server.url = "other"; done(); drain()
    check("统计期间切换服务器取消入库", calls.map == 0 and #results == 1 and not results[1].ok)
    ms.prepare_metrics = prepare
end

reset(); lists = { { url = "same-prefix-wrong-book" },
    { url = "valid", text = "valid.InkBridge.txt" }, { url = "empty" } }
payloads["same-prefix-wrong-book"] = record("异书正文", BOOK_OTHER_ID)
payloads.valid = record("真实云端墨桥正文")
payloads.empty = record(nil)
refresh(); drain()
local r = History.load().books[1].records
check("完整书籍身份拒绝短哈希碰撞", #r == 1 and r[1].text == "真实云端墨桥正文")
check("保留远端设备来源", r[1].source == "墨桥 · Kindle")
check("保留原时间而非下载时间", r[1].time == 100)
check("原文件管理器未伪装打开文档", plugin.ui.document == nil and plugin.ui.untouched)
check("通过短哈希筛选请求", calls.prefixes[1] == BOOK_A_ID:sub(1, 8))
check("首页只读刷新绝不删除云端", delete_count == 0)

reset(); lists = { { url = "dup1" }, { url = "dup2" } }
payloads.dup1, payloads.dup2 = record("相同正文"), record("相同正文")
refresh(); drain()
check("重复载荷不会凑够三条", #History.load().books[1].records == 1)

reset()
for i = 1, 10 do lists[i] = { url = "r" .. i }; payloads["r" .. i] = record("正文" .. i, nil, i) end
refresh(); drain()
check("单书最多下载六份有界载荷", calls.download == 6)
check("首页缓存依然每书最多三条", #History.load().books[1].records == 3)

reset(); books = {}
for i = 1, 5 do books[i] = { file = "b" .. i, title = "书" .. i } end
refresh(); drain()
check("只读取最近三本", calls.list == 3 and calls.moon == 3)

reset(); moons = "po"; positions = { snippet = "静读天下源坐标还原正文", character_percent = 0.5, anchor_note = "短段退回前段" }
refresh(); drain()
r = History.load().books[1].records[1]
check("无墨桥历史也读Moon当前位置", r.text == positions.snippet and calls.moon == 1)
check("Moon原时间未知只记录读取时间", r.time == nil and r.observed_at ~= nil)
check("Moon比例保留", r.percent == 0.5)
check("短段回退说明保留", r.note == "短段退回前段")
check("明确Moon来源", r.source == "静读天下")

reset(); lists = false; moons = "po"; positions = { snippet = "墨桥列目录失败但Moon仍可读" }
refresh(); drain()
check("部分失败不丢另一来源", History.load().books[1].records[1].text == positions.snippet)
check("部分失败明确提示", results[1].message:find("未取到", 1, true) ~= nil)

reset(); moons = "throw"
books[2] = { file = "book-b", title = "B" }
refresh(); drain()
check("静读来源异常不阻断同页剩余书籍", calls.list == 2 and calls.moon == 2
    and #results == 1 and results[1].ok and results[1].message:find("部分来源", 1, true))

reset(); lists = "throw"; refresh(); drain()
check("provider异常解锁并报告失败", not Sync.running and #results == 1 and not results[1].ok)
reset(); identity = "missing"; refresh(); drain()
check("无法核对书籍不读取该书", calls.list == 0 and calls.moon == 0)
reset(); identity = "throw"; refresh(); drain()
check("身份计算异常不让首页崩溃", #results == 1 and not results[1].ok and not Sync.running)

reset(); refresh(); online = false; drain()
check("中途断网不会卡锁", calls.list == 0 and not Sync.running and not results[1].ok)
reset(); lists = { { url = "late" } }
local late
downloader = function(_, cb) late = cb end
refresh(); drain()
check("挂起时等待回调", Sync.running and late ~= nil)
local timeout = next(timers); timeout()
check("缺失provider回调可超时退出", not Sync.running and #results == 1 and not results[1].ok)
late(true, record("超时后的过期正文")); drain()
check("超时后的迟到回调不写缓存", #History.load().books == 0 and #results == 1)

reset(); lists = { { url = "target-switch" } }
downloader = function(_, cb)
    plugin.server.address = "https://other.invalid"
    cb(true, record("不应混入新目标的正文", BOOK_A_ID))
end
refresh(); drain()
check("读取中WebDAV目标变化时不混入新目标记录", #History.load().books == 0
    and #results == 1 and not results[1].ok and results[1].message:find("目标已变化", 1, true) ~= nil)

reset(); History.add("book-a", record("保留原缓存"), "墨桥", 100, BOOK_A_ID)
lists = { { url = "failure" } }; payloads.failure = false
refresh(); drain()
check("读取失败不清空既有缓存", History.load().books[1].records[1].text == "保留原缓存")

reset()
lists = { { url = "safe-url" }, { url = "second-safe-url" }, { url = "prefix-collision" } }
payloads["safe-url"] = record("本书云端正文", BOOK_A_ID, 100)
payloads["second-safe-url"] = record("本书另一条云端正文", BOOK_A_ID, 102)
payloads["prefix-collision"] = record("异书云端正文", BOOK_OTHER_ID, 101)
History.add("book-a", record("本机缓存"), "墨桥", 200, BOOK_A_ID)
local delete_result
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("仅删除完整书籍身份匹配的云端文件", delete_result and delete_result[1]
    and delete_count == 2 and deleted_paths[1] == "safe-url" and deleted_paths[2] == "second-safe-url")
check("整书删除每条都携带预检强ETag", delete_etags[1] == '"version-1"' and delete_etags[2] == '"version-1"')
check("云端批量删除保留本地缓存", #History.load().books == 1
    and History.load().books[1].records[1].text == "本机缓存")

reset()
lists = { { url = "wrong-book" } }
payloads["wrong-book"] = record("云端正文", BOOK_A_ID, 100)
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = "stale-book-id" },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("本机书籍身份变化时拒绝整批云端删除", delete_result and not delete_result[1] and delete_count == 0)

reset(); identity = "invalid"
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
check("无效格式的完整身份在列云端前拒绝删除", delete_result and not delete_result[1]
    and calls.list == 0 and delete_count == 0)

reset()
lists = { { url = "valid-first" }, { url = "broken-second" } }
payloads["valid-first"] = record("本书云端正文", BOOK_A_ID, 100)
payloads["broken-second"] = false
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("云端预检未全部完成时拒绝任何删除", delete_result and not delete_result[1] and delete_count == 0)

reset()
lists = { { url = "refused" } }
payloads.refused = record("服务器拒绝的正文", BOOK_A_ID, 100)
History.add("book-a", record("本机缓存保留"), "墨桥", 100, BOOK_A_ID)
delete_ok = false
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("服务器拒绝时本机缓存保留", delete_result and not delete_result[1]
    and delete_count == 1 and History.load().books[1].records[1].text == "本机缓存保留")

reset()
lists = { { url = "weak-etag" } }
payloads["weak-etag"] = record("需保留的云端正文", BOOK_A_ID, 100)
etags["weak-etag"] = 'W/"weak"'
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("没有强ETag时整批云端删除中止", delete_result and not delete_result[1] and delete_count == 0)

reset(); lists = { { url = "timeout-before-verify" } }
payloads[lists[1].url] = record("超时后不可再预检")
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
next(timers)(); drain()
check("超时后已排队的预检不再发下载", delete_result and not delete_result[1]
    and calls.download == 0 and delete_count == 0 and not Sync.deleting)

reset(); lists = { { url = "timeout-before-delete" } }
payloads[lists[1].url] = record("预检完成但删除前已超时")
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
table.remove(queue, 1)(); table.remove(queue, 1)()
next(timers)(); drain()
check("超时后已排队的删除不再发请求", delete_result and not delete_result[1]
    and calls.download == 1 and delete_count == 0 and not Sync.deleting)
do
    reset(); lists = {{url="pending"}}
    payloads.pending = record("预检完成，尚未删除")
    local unschedule, removed, notified = UI.unschedule
    UI.unschedule = function(self, fn)
        if queue[1] == fn then removed = fn end
        unschedule(self, fn)
    end
    Sync.delete_book_remote(plugin, books[1], function() notified = true end)
    table.remove(queue,1)(); table.remove(queue,1)()
    require("inkbridge_lifecycle").invalidate()
    UI.unschedule = unschedule
    check("断网撤销下一帧批量删除", removed and removed == queue[1] and not next(timers))
    drain()
    check("断网后不会继续删除或通知", not notified and delete_count == 0 and not Sync.deleting)
end

reset()
lists = { { url = "short-hash-collision" } }
payloads["short-hash-collision"] = record("异书正文", BOOK_OTHER_ID)
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("短哈希碰撞的异书记录不会删除", delete_result and delete_result[1]
    and delete_count == 0)

reset()
lists = { { url = "target-change" } }
downloader = function(path, cb)
    plugin.server.address = "https://other.invalid"
    cb(true, record("原目标上的正文", BOOK_A_ID, 100), nil, '"version-1"')
end
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("删除过程同步目标变化时停止后续请求", delete_result and not delete_result[1]
    and delete_count == 0 and delete_result[2]:find("目标已变化", 1, true) ~= nil)

reset()
for i = 1, 320 do
    local url = "many-records-" .. i
    lists[i] = { url = url }
    payloads[url] = record("记录" .. i, BOOK_A_ID, i)
end
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain(2000)
check("大量历史逐条让出UI队列且删除完成", delete_result and delete_result[1]
    and delete_count == 320 and #queue == 0)

local webdav = require("inkbridge_webdav")
local original_list, original_download, original_delete =
    webdav.list_history, webdav.download, webdav.delete_file
reset()
webdav.list_history = function() error("list provider exception") end
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
check("列目录派发异常安全结束并释放锁", delete_result and not delete_result[1] and not Sync.deleting)

reset(); lists = { { url = "download-throws" } }
webdav.download = function() error("download provider exception") end
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("预检派发异常不删除并释放锁", delete_result and not delete_result[1]
    and delete_count == 0 and not Sync.deleting)

reset(); lists = { { url = "delete-throws" } }
webdav.delete_file = function() error("delete provider exception") end
delete_result = nil
Sync.delete_book_remote(plugin, { file = "book-a", book_id = BOOK_A_ID },
    function(ok, message) delete_result = { ok, message } end)
drain()
check("删除派发异常停止批次并释放锁", delete_result and not delete_result[1]
    and delete_count == 0 and not Sync.deleting)
webdav.list_history, webdav.download, webdav.delete_file =
    original_list, original_download, original_delete
print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
