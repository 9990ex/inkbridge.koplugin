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
do
    local file, saved = files[book.file], values[Download.KEY][1]
    file.change = 2 -- readhistory.lua 用 touch 更新访问时间，保留 mtime。
    check("正常开书只改变 ctime，旧下载仍可直开", binding() == book.file)
    file.change = 3
    check("重复阅读后刷新保留绑定且不改写原记录", binding() == book.file and saved.change == 1)
    file.modification = 2
    check("完整 ID 和大小相同但本地修改时间变化仍拒绝", binding() == nil)
    file.modification = 1
    saved.id = id:sub(1, 8) .. string.rep("b", 24)
    check("同大小同时间同短哈希换书仍核对完整 ID", binding() == nil)
    saved.id = id
    file.mode = "link"
    check("原书被替换为符号链接时拒绝绑定", binding() == nil)
    file.mode = "file"
    plugin.server.username = "other"
    check("切换账号后不沿用下载绑定", binding() == nil)
    plugin.server.username = "lab"
    file.change = saved.change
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

do
    local state, calls = require("inkbridge_state"), 0
    local original = state.book_id
    state.book_id = function() calls=calls+1; return id end
    local remote, saved = {}, {}
    for i=1,1000 do
        local name = "test"..i..".epub"
        local path, file = "books/"..name, "/local/"..name
        files[file]={mode="file",size=4,modification=1}
        remote[i]={path=path,title=name,item={filesize=4}}
        saved[i]={path=path,file=file,id=id,origin=plugin.server,size=4,modification=1}
    end
    values[Download.KEY]=saved
    local bindings=Download.bindings(plugin.server,remote,true)
    local books=require("inkbridge_library").catalog({}, {}, {}, function()return true end, state.book_id,remote,bindings)
    check("千本已下载书目每本只核对一次身份",#books==1000 and books[1000].id==id and calls==1000)
    check("书目保留核验时本地大小和修改时间",books[1].size==4 and books[1].modification==1)
    state.book_id=original
end

do
    local life = require("inkbridge_lifecycle")
    local ui = require("ui/uimanager")
    local removed
    ui.unschedule = function(_, fn) removed = fn end
    plugin, book = setup()
    cancel, result = begin(plugin, book)
    life.invalidate()
    check("派发前断网撤销下载回调，清理目录", removed == ticks[1] and not Download.running and result()[4] == "cancelled")
    tick()
    check("迟到回调不会启动下载进程", not worker)
    plugin, book = setup()
    cancel, result = begin(plugin, book); tick()
    life.suspended = true; life.invalidate(); life.suspended = false
    check("休眠通知独立下载进程停止", worker.cancelled and not worker.options.valid())
    complete()
    check("恢复后旧下载不发布、不提示重试", not Download.running and not book.file and result()[4] == "cancelled")
    ui.unschedule = nil
end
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
    if kind == "settings" then check("已保存但记录失败不提示重下", outcome[3]=="/local/test.txt" and outcome[4]=="saved") end
    if kind == "timeout" then check("超时允许重试", outcome[4]=="retry") end
    if kind:find("cancel") then check("取消不触发重试", outcome[4]=="cancelled") end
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
check("离线可手动重试", result()[4]=="retry")
plugin,book=setup()
cancel,result=begin(plugin,book); tick()
local old=worker
old.task(); old.done(false,"断网")
check("传输失败清理暂存允许重试", result()[4]=="retry" and not files[old.options.stage_path] and not Download.running)
cancel,result=begin(plugin,book); tick(); old.done(true)
check("上次迟到结果不能影响重试", Download.running and not result())
complete()
check("重试成功", result()[1] and book.file=="/local/test.txt")
plugin,book=setup()
cancel,result=begin(plugin,book); tick(); worker.task()
files[worker.options.stage_path].size=1
worker.done(true)
check("暂存文件截断拒绝发布", not result()[1] and not files["/local/test.txt"] and not Download.running)
plugin,book=setup()
cancel,result=begin(plugin,book); tick(); worker.task()
local stage=worker.options.stage_path
files[stage:match("^(.+)/book.part$")].mode="link"
worker.done(true)
check("暂存目录被换为链接时不删除链接下文件", files[stage] and not result()[1] and not Download.running)
plugin,book=setup()
cancel,result=begin(plugin,book,function() error("检查异常") end); tick()
check("启动检查异常释放锁", not result()[1] and not Download.running and not worker)
plugin,book=setup()
cancel,result=begin(plugin,book); tick(); worker.task()
local publish=package.loaded.inkbridge_fileio.publish_new
package.loaded.inkbridge_fileio.publish_new=function(src,dst)
    publish(src,dst); files[dst].size=1; return true
end
worker.done(true)
package.loaded.inkbridge_fileio.publish_new=publish
check("发布后大小变化不建立绑定也不重下", result()[4]=="saved" and not values[Download.KEY] and not book.file)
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
