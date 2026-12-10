-- 下载编排与来源绑定：内存文件系统、可控子进程桩，不触碰真实书籍。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end
local files, values, ticks, clock, worker, connected, fail_publish, fail_save
local id = string.rep("a", 32)
G_reader_settings = { readSetting = function(_, key) return values[key] end,
    saveSetting = function(_, key, value) if fail_save then error("设置失败") end; values[key] = value end }
package.loaded["ui/uimanager"] = { nextTick = function(_, fn) ticks[#ticks + 1] = fn end }
package.loaded["ui/time"] = { now = function() return clock end, s = function(n) return n end }
package.loaded["ui/network/manager"] = { isConnected = function() return connected end }
package.loaded["inkbridge_state"] = { book_id = function() return id end }
local lfs = { symlinkattributes = function(path, key)
    local row = files[path]; return key and row and row[key] or not key and row or nil
end, attributes = function(path) return files[path] end,
    mkdir = function(path) if files[path] then return false end; files[path] = { mode = "directory" }; return true end,
    rmdir = function(path) files[path] = nil; return true end }
package.loaded["libs/libkoreader-lfs"] = lfs
package.loaded["inkbridge_webdav"] = {
    _is_safe_remote_path = function(path)
        return type(path) == "string" and not path:find("..", 1, true) and not path:find("\\", 1, true)
    end,
    download_file = function(_, _, path, done, options)
        files[path] = { mode = "file", size = 3, modification = 1, change = 1 }
        if options.progress then options.progress(3, options.size) end
        done(true)
    end,
}
package.loaded["inkbridge_fileio"] = { publish_new = function(stage, path)
    if fail_publish or files[path] then return false end
    files[path], files[stage] = files[stage], nil; return true
end }
package.loaded["inkbridge_download_worker"] = { start = function(task, done, options)
    worker = { task = task, done = done, options = options }
    return function() worker.cancelled = true end
end }
local original_remove = os.remove
os.remove = function(path) files[path] = nil; return true end
local Download = require("inkbridge_library_download")
local function setup()
    files, values, ticks, clock, worker, connected, fail_publish, fail_save =
        { ["/local"] = { mode = "directory" } }, {}, {}, 0, nil, true, false, false
    Download.running = nil
    local plugin = { server = { type = "webdav", address = "http://test.invalid", url = "books", username = "lab" } }
    local book = { title = "test.txt", remote = { path = "books/test.txt", title = "test.txt", item = { filesize = 3 } } }
    return plugin, book
end
local function begin(plugin, book, guard)
    local result, calls = nil, 0
    local cancel = Download.start(plugin, book, "/local", function(...)
        result = { ... }; calls = calls + 1
    end, guard)
    return cancel, function() return result, calls end
end
local function tick() table.remove(ticks, 1)() end
local function complete() local ok, message = worker.task(); worker.done(ok, message) end
local plugin, book = setup()
local matching_record = { book_id = id }
local stale_id = string.rep("b", 32)
book.cloud_id = stale_id
book.cloud_records = { { book_id = stale_id }, matching_record }
book.remote.item.modification = 100
local cancel, result = begin(plugin, book)
check("下载先让出UI再启动子进程", Download.running and not worker and #ticks == 1)
tick(); complete()
local r = result()
check("完整下载发布后建立来源绑定", r[1] and book.file == "/local/test.txt"
    and Download.bindings(plugin.server, { book.remote })[book.remote.path] == book.file)
check("来源绑定不保存密码", values[Download.KEY][1].origin.password == nil)
check("成功后清理暂存和运行锁", not Download.running and not files["/local/.inkbridge-download-" .. os.time() .. "-1"])
check("下载确定身份后只展示该版本的云端记录", book.cloud_id == id and #book.cloud_records == 1
    and book.cloud_records[1] == matching_record)
local function binding()
    return Download.bindings(plugin.server, { book.remote })[book.remote.path]
end
book.remote.item.filesize = 4
check("云端同路径文件大小变化使绑定失效", binding() == nil)
book.remote.item.filesize, book.remote.item.modification = 3, 101
check("云端同路径等大文件更新时间变化使绑定失效", binding() == nil)
book.remote.item.modification = nil
check("服务器未给修改时间时仍可按已有信息识别绑定", binding() == book.file)
values[Download.KEY][1].remote_modification = nil
book.remote.item.modification = 101
check("旧绑定没有远端修改时间时仍可按已有信息识别", binding() == book.file)
book.remote.item.filesize = nil
check("服务器缺少大小和旧绑定缺少时间时保留既有绑定", binding() == book.file)
files[book.file].size = 99
check("本机文件变化使绑定失效", Download.bindings(plugin.server, { book.remote })[book.remote.path] == nil)

for _, kind in ipairs({ "cancel_before", "cancel_during", "target", "guard", "timeout", "collision", "publish", "settings" }) do
    plugin, book = setup()
    local valid = true
    cancel, result = begin(plugin, book, function() return valid end)
    if kind == "cancel_before" then cancel(); tick()
    else
        tick()
        if kind == "cancel_during" then cancel(); check("取消传给子进程", worker.cancelled) end
        if kind == "target" then plugin.server.address = "http://changed.invalid" end
        if kind == "guard" then valid = false end
        if kind == "timeout" then clock = 301 end
        if kind == "collision" then files["/local/test.txt"] = { mode = "file", original = true } end
        fail_publish, fail_save = kind == "publish", kind == "settings"
        complete()
    end
    local outcome, calls = result()
    check("失败只回调一次且释放锁 " .. kind, outcome and not outcome[1] and calls == 1 and not Download.running)
    check("失败不误建下载标识 " .. kind, not book.file and not values[Download.KEY])
    if kind == "collision" then check("不覆盖落盘前新占用目标", files["/local/test.txt"].original) end
end

plugin, book = setup()
files["/local/test.txt"] = { mode = "file", original = true }
cancel, result = begin(plugin, book); tick(); complete()
check("预先同名自动另存且不覆盖", result()[1] and book.file == "/local/test (1).txt" and files["/local/test.txt"].original)
plugin, book = setup()
book.remote.path, book.remote.title = "books/link/test.txt", "test.txt"
files["/local/link"] = { mode = "link" }
cancel, result = begin(plugin, book)
check("拒绝符号链接目录且不启动下载", not result()[1] and not Download.running and #ticks == 0)
plugin, book = setup(); book.remote.path = "other/test.txt"
cancel, result = begin(plugin, book)
check("拒绝书库之外路径", not result()[1] and #ticks == 0)
plugin, book = setup(); connected = false
cancel, result = begin(plugin, book)
check("离线不启动下载", not result()[1] and #ticks == 0)
plugin, book = setup()
local received = {}
Download.start(plugin, book, "/local", function() end, nil,
    function(bytes, total) received[#received + 1] = { bytes, total } end)
tick()
check("下载编排提供暂存路径及总大小", worker.options.stage_path:find("book.part", 1, true) and worker.options.total_bytes == 3)
worker.task(worker.options.progress)
check("Android进度从sink传到弹窗", #received == 1 and received[1][1] == 3 and received[1][2] == 3)
worker.done(true)
worker.options.progress(3, 3)
check("完成后忽略迟到进度", #received == 1)
os.remove = original_remove
print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
