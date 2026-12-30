package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end

local Library = require("inkbridge_library")
local id = "0123456789abcdef0123456789abcdef"
local same = Library.catalog({ { file = "a.epub" } }, {
    { file = "a.epub", book_id = id, records = { { text = "cached one" }, { text = "cached two" } } },
}, { { book_id = id, title = "A", record = { text = "cloud one" } } }, function() return true end,
function() return id end)
check("完整书籍身份合并本机与云端来源", #same == 1 and #same[1].local_records == 2
    and #same[1].cloud_records == 1)

local other_id = "fedcba9876543210fedcba9876543210"
local split = Library.catalog({ { file = "a.epub" } }, {
    { file = "a.epub", book_id = id, records = { { text = "old identity" } } },
}, { { book_id = other_id, title = "A", record = { text = "new identity" } } },
function() return true end, function() return id end)
check("不同完整身份不合并", #split == 2)
local catalog = Library.catalog({ { file = "/reader/Root.epub" } }, {}, {
    { book_id = id, title = "Root.epub", record = { text = "cloud" } },
}, function() return true end, function() return id end, {
    { path = "/dav/Root.epub", title = "Root.epub" },
    { path = "/dav/Other.epub", title = "Other.epub" },
})
check("真实 WebDAV 书目与同名本机书/云端历史汇总", #catalog == 2
    and catalog[2].remote.path == "/dav/Root.epub" and catalog[2].file == "/reader/Root.epub"
    and #catalog[2].cloud_records == 1)

local duplicate_remote = Library.catalog({}, {}, {}, function() return false end, function() return id end, {
    { path = "/one/Same.epub", title = "Same.epub" }, { path = "/two/Same.epub", title = "Same.epub" },
})
check("不同远端路径同名书不能相互覆盖", #duplicate_remote == 2
    and duplicate_remote[1].remote.path ~= duplicate_remote[2].remote.path)
local renamed = Library.catalog({ { file = "/local/New.epub" } }, {}, {
    { book_id = id, title = "Old.epub", record = {} },
}, function() return true end, function() return id end, { { path = "/Old.epub", title = "Old.epub" } })
local bound
for _, book in ipairs(renamed) do if book.id == id then bound = book end end
check("改名后仍按完整身份挂载云记录", bound and #bound.cloud_records == 1)
local conflict = Library.catalog({ { file = "/local/Same.epub" } }, {}, {
    { book_id = other_id, title = "Same.epub", record = {} },
}, function() return true end, function() return id end, { { path = "/Same.epub", title = "Same.epub" } })
check("同名不同身份不混合云记录", #conflict == 2)
for _, book in ipairs(conflict) do
    if book.id == id then check("本地身份冲突不挂云记录", #book.cloud_records == 0) end
end
local ambiguous = Library.catalog({}, {}, { { book_id = id, title = "Same.epub", record = {} } },
    function() return false end, function() end, {
        { path = "/one/Same.epub", title = "Same.epub" }, { path = "/two/Same.epub", title = "Same.epub" },
    })
check("同名远端歧义不强绑记录", #ambiguous == 3)
local distinct_versions = Library.catalog({}, {}, {
    { book_id = id, title = "Same.epub", record = {} },
    { book_id = other_id, title = "Same.epub", record = {} },
}, function() return false end, function() return nil end, {
    { path = "/dav/Same.epub", title = "Same.epub" },
})
local separate_ids = #distinct_versions == 2
for _, book in ipairs(distinct_versions) do
    separate_ids = separate_ids and #book.cloud_records == 1
        and (book.id or book.cloud_id) == book.cloud_records[1].book_id
end
check("同名云端书的不同完整身份各自归组", separate_ids)
local identity_failure = Library.catalog({ { file = "/broken.epub" } }, {}, {}, function() return true end,
    function() error("cannot identify") end)
check("单个文件身份计算失败时仍显示在书库", #identity_failure == 1
    and identity_failure[1].file == "/broken.epub" and identity_failure[1].id == nil)

local old_webdav, old_network = package.loaded["inkbridge_webdav"], package.loaded["ui/network/manager"]
local old_ui, old_home_sync = package.loaded["ui/uimanager"], package.loaded["inkbridge_home_sync"]
local folder_map = {
    ["/books"] = {
        { is_folder = true, text = "fiction/", url = "/books/fiction" },
        { is_folder = true, text = "Root.sdr/", url = "/books/Root.sdr" },
        { is_file = true, text = "Root.epub", url = "/books/Root.epub" },
    },
    ["/books/fiction"] = {
        { is_folder = true, text = "series/", url = "/books/fiction/series" },
    },
    ["/books/Root.sdr"] = { { is_file = true, text = "Hidden.epub", url = "/books/Root.sdr/Hidden.epub" } },
    ["/books/fiction/series"] = {
        { is_file = true, text = "Nested.pdf", url = "/books/fiction/series/Nested.pdf" },
    },
    ["/sync"] = {
        { is_file = true, text = "Root-0101-010101-KO.01234567.InkBridge.txt",
            url = "/sync/Root-0101-010101-KO.01234567.InkBridge.txt" },
    },
}
package.loaded["ui/network/manager"] = { isConnected = function() return true end }
package.loaded["ui/uimanager"] = {
    nextTick = function(_, fn) fn() end,
    scheduleIn = function() end,
    unschedule = function() end,
}
package.loaded["inkbridge_home_sync"] = { running = false }
package.preload.logger = function() return { warn = function() end } end
package.loaded["inkbridge_webdav"] = {
    _is_safe_remote_path = function() return true end,
    _is_inkbridge_record = function() return true end,
    list_folder = function(_, path, cb, include_folders)
        check("WebDAV 目录按扫描模式读取", include_folders == true or path == "/sync")
        cb(true, folder_map[path] or {})
    end,
    download = function(client, _, cb)
        check("跨目录读取继承真实下载暂存接口", client:_download_staging_path() == "library-test.tmp")
        cb(true, {
        book_id = id, book_name = "Root.epub", text_anchor = "cloud history",
        updated_at = 100, device_label = "KOReader", percent = 0.5,
    }, nil, '"record-v1"') end,
}
local scan_result
do
    local ui = package.loaded["ui/uimanager"]
    local saved, tasks, result = ui.scheduleIn, {}
    ui.scheduleIn = function(_, delay, fn) tasks[fn] = delay end
    ui.unschedule = function(_, fn) tasks[fn] = nil end
    local function take(delay)
        for fn, d in pairs(tasks) do if d == delay then tasks[fn] = nil; return fn end end
        error("缺少调度任务")
    end
    local client = {server={type="webdav",url="/books"}}
    local progress
    local cancel = Library.scan(client, function(...) result={...} end,
        {delay=0.01,progress=function(p) progress=p end})
    take(0.01)(); take(0.01)()
    check("云端按目录报告进度", progress and progress.books == 1 and progress.folders == 1)
    local late = take(0.01)
    cancel(true); cancel(true)
    check("云端停止释放忙状态和超时", not Library.busy and not next(tasks) and result and not result[1])
    local retry = Library.scan(client, function() error("不应完成") end, {delay=0.01})
    late()
    check("旧任务不能结束新扫描", Library.busy and next(tasks))
    retry()
    check("关闭撤销所有任务", not Library.busy and not next(tasks))
    Library.scan(client, function(...) result={...} end, {delay=0.01})
    take(90)()
    check("超时后释放队列", not Library.busy and not next(tasks) and result[2]:find("超时"))
    local network = package.loaded["ui/network/manager"]
    local connected = network.isConnected
    Library.scan(client, function(...) result={...} end, {delay=0.01})
    network.isConnected = function() return false end
    take(0.01)()
    check("批间断网释放忙状态和超时", not Library.busy and not next(tasks) and result[2]:find("断开"))
    network.isConnected = connected
    local web = package.loaded["inkbridge_webdav"]
    local list, calls = web.list_folder, 0
    web.list_folder = function(c,path,cb,folders)
        calls = calls+1
        list(c,path,cb,folders)
    end
    local function browse(path)
        result=nil
        Library.scanFolder(client,path,function(...) result={...} end)
        take(0.01)()
        return result
    end
    browse("books")
    check("首屏仅一次列目录", calls==1 and result[1] and #result[4]==1 and #result[5]==1 and not next(tasks))
    browse("books/fiction")
    check("子目录不预读下级", calls==2 and result[1] and #result[4]==0 and #result[5]==1)
    browse("other")
    check("拒绝根目录外请求", calls==2 and result[1]==false and not Library.busy)
    local files, cache = {}, {}
    for i=1,801 do files[i]={text=i..".txt",url="/books/"..i..".txt",is_file=true} end
    web.list_folder=function(_,_,cb) cb(true,files) end
    local stop=Library.scanFolder(client,"books",function() error("迟到结果") end)
    take(0.01)(); stop()
    check("大目录批间可停止", not next(tasks) and not Library.busy)
    browse("books")
    for i=1,8 do take(0.01)() end
    check("大目录批次读全", result[1] and #result[4]==801 and not next(tasks))
    for i=1,5 do Library.cacheFolder(cache,i,{}, {}) end
    check("最多四个目录", #cache==4 and cache[1].path==2)
    Library.cacheFolder(cache,6,files,{})
    check("大目录不缓存", #cache==4 and cache[4].path==5)
    files[801]=nil
    Library.cacheFolder(cache,7,files,{})
    Library.cacheFolder(cache,8,{},{{}})
    check("缓存总量上限", #cache==1 and cache[1].path==8)
    web.list_folder=list
    ui.scheduleIn, ui.unschedule = saved, function() end
end
Library.scan({ server = { type = "webdav", url = "/books" },
    sync_server = { type = "webdav", url = "/sync" },
    _download_staging_path = function() return "library-test.tmp" end }, function(...)
    scan_result = { ... }
end)
check("书库扫描包含根目录与嵌套电子书", scan_result and scan_result[1]
    and #scan_result[4] == 2 and scan_result[4][1].path == "/books/Root.epub"
    and scan_result[4][2].path == "/books/fiction/series/Nested.pdf")
check("递归扫描仍提取目录内墨桥历史", scan_result and #scan_result[2] == 1
    and scan_result[2][1].book_id == id)
do
    local web = package.loaded.inkbridge_webdav
    local list, get = web.list_folder, web.download
    local server = {type="webdav",url="/sync"}
    local client = {server=server}
    local found, late, request, gets, folders = nil, nil, nil, 0, 0
    web.list_folder = function() folders = folders + 1 end
    web.list_history = function(_, prefix, cb, legacy)
        check("单书筛选前八位且保留旧版扩展名", prefix == "01234567" and legacy)
        local items = {}
        local function add(name, dir)
            items[#items+1] = {is_file=true, text=name, url=(dir or "/sync/")..name}
        end
        for i=1,1000 do add(i..".deadbeef.InkBridge.txt") end
        add("fake.01234567.InkBridge.txt", "/wrong/")
        add("collision.01234567.InkBridge.txt")
        add("target.01234567.InkBridge.txt")
        add("target.01234567.InkBridge.txt")
        items[#items+1] = {is_folder=true, url="/sync/subdir", text="subdir"}
        add("InkBridge-01234567-old.json")
        cb(true, items)
    end
    web.download = function(_, path, cb)
        gets = gets + 1
        cb(true, {book_id=path:find("collision",1,true) and "01234567"..string.rep("f",24) or id},nil,'"v1"')
    end
    Library.scan(client, function(ok, rows) found = ok and rows end, {book_id=id})
    check("单书查询跳过千条无关记录、重复和越界路径", folders == 0 and gets == 3)
    check("短哈希冲突不入库，保留旧格式、目标快照及版本", found and #found == 2 and found[1].book_id == id
        and found[1].server ~= server and found[1].etag == '"v1"' and found[2].item.text == "InkBridge-01234567-old.json")
    web.download = function(c, _, cb) request, late = c, cb; gets = gets + 1 end
    local cancel = Library.scan(client, function() error("关页不回调") end, {book_id=id})
    cancel(); late(false)
    check("单书关页使在途请求失效，不处理下一条", not request._target_valid() and not Library.busy and gets == 4)
    local cancelled
    Library.scan(client, function(_,_,_,_,_,stopped) cancelled = stopped end, {book_id=id})
    require("inkbridge_lifecycle").invalidate(); late(false)
    check("断网取消扫描不派发下一条", cancelled and not Library.busy and gets == 5)
    web.list_folder, web.download, web.list_history = list, get, nil
end
do
    local web = package.loaded["inkbridge_webdav"]
    local download = web.download
    local server = {type="webdav", address="https://sync.invalid", url="/sync", username="a", password="p"}
    local plugin = {server=server, _download_staging_path=function() return "library-test.tmp" end}
    local row
    Library.scan(plugin, function(ok, rows) if ok then row=rows[1] end end)
    check("真实扫描返回独立的同步配置快照", row and row.server ~= server and Library.same_target(row.server, server))
    local book = {id=id}
    local calls, reads, result, pending, mode, deleted, tag = 0, 0
    local path = row.item.url
    web.strong_etag = function(value) return value == '"record-v1"' end
    web.download = function(client, url, cb)
        reads = reads + 1
        if mode == "wait" then pending = cb; return end
        cb(true, {book_id=mode == "other" and other_id or id}, nil, mode == "stale" and '"v2"' or '"record-v1"')
    end
    web.delete_file = function(client, url, cb, etag)
        calls, deleted, tag = calls+1, url, etag
        if mode == "throw" then error("provider exception") end
        cb(mode ~= "reject")
    end
    local function remove(action)
        calls, reads, result, mode = 0, 0, nil, action
        Library.delete_cloud(plugin, book, row, function(ok) result = ok end)
    end
    remove()
    check("从扫描结果只删选中的原路径并携带强版本", result and calls==1 and reads==1 and deleted==path and tag==row.etag)
    for _,key in ipairs({"address","username","password","url","type"}) do
        local value = server[key]; server[key] = "changed"; remove(); server[key] = value
        check("扫描后更改目标不派发读删："..key, result==false and calls==0 and reads==0)
    end
    row.item.url = "/other/"..row.item.text; remove(); row.item.url = path
    check("拒绝把同名记录换到其他目录", result==false and calls==0 and reads==0)
    for _,kind in ipairs({"stale","other"}) do
        remove(kind)
        check("回读版本或书籍不符不删："..kind, result==false and reads==1 and calls==0 and not Library.busy)
    end
    for _,kind in ipairs({"throw","reject"}) do
        remove(kind)
        check("删除异常或拒绝后释放忙状态："..kind, result==false and calls==1 and not Library.busy)
    end
    remove("wait")
    plugin.server = {type="webdav",url="/other"}
    if pending then pending(true,{book_id=id},nil,row.etag) end
    check("核验期间更换整个服务器表也会停止", pending and result==false and calls==0 and not Library.busy)
    plugin.server = server; pending = nil; remove("wait")
    row.item.url = "/sync/unrelated.txt"
    if pending then pending(true,{book_id=id},nil,row.etag) end
    check("核验后条目路径变化不会删到另一份记录", pending and result==false and calls==0 and not Library.busy)
    row.item.url = path
    local old_state = package.loaded.inkbridge_state
    local old_fs = package.loaded["libs/libkoreader-lfs"]
    package.loaded["libs/libkoreader-lfs"] = {symlinkattributes=function() return {mode="file"} end}
    local disk_id = id
    package.loaded.inkbridge_state = {book_id=function()return disk_id end}
    book.file = "/books/test.epub"
    pending=nil; remove("wait"); disk_id=other_id
    if pending then pending(true,{book_id=id},nil,row.etag) end
    check("等待云端回读时本地换书，拒绝后续删除",pending and result==false and calls==0 and not Library.busy)
    disk_id=id; remove()
    check("本地原书两次核对通过才条件删除", result and calls==1 and deleted==path and tag==row.etag)
    package.loaded["libs/libkoreader-lfs"] = old_fs
    package.loaded.inkbridge_state = old_state
    web.download, web.delete_file, web.strong_etag = download, nil, nil
end
do
    local base = { type = "webdav", address = "https://library.invalid", url = "/books", username = "a", password = "p" }
    for _, key in ipairs({ "address", "username", "password", "url" }) do
        local target = {}; for k, v in pairs(base) do target[k] = v end
        target[key] = "different"
        local listed, completed = {}, false
        package.loaded["inkbridge_webdav"].list_folder = function(client, _, cb)
            listed[#listed + 1] = client.server
            cb(true, {})
        end
        Library.scan({ server = base, sync_server = target }, function(ok) completed = ok end)
        check("独立同步目标使用快照且不因同目录被跳过 " .. key, completed and #listed == 2
            and listed[2] ~= target and Library.same_target(listed[2], target))
    end
    local equal = {}; for k, v in pairs(base) do equal[k] = v end
    local count = 0
    package.loaded["inkbridge_webdav"].list_folder = function(_, _, cb) count = count + 1; cb(true, {}) end
    Library.scan({ server = base, sync_server = equal }, function() end)
    check("完全相同的服务器账号目录只扫描一次", count == 1)

    local changed = { type = "webdav", address = "https://library.invalid", url = "/books" }
    local result
    package.loaded["inkbridge_webdav"].list_folder = function(_, _, cb)
        changed.address = "https://different.invalid"
        cb(true, {})
    end
    Library.scan({ server = changed }, function(ok, message) result = { ok, message } end)
    check("扫描途中原地修改WebDAV目标时明确终止并释放锁", result and not result[1]
        and result[2]:find("目标已变化", 1, true) ~= nil and not Library.busy)
end
package.loaded["inkbridge_webdav"], package.loaded["ui/network/manager"] = old_webdav, old_network
package.loaded["ui/uimanager"], package.loaded["inkbridge_home_sync"] = old_ui, old_home_sync

old_webdav = package.loaded["inkbridge_webdav"]
package.loaded["inkbridge_webdav"] = {
    _is_safe_remote_path = function() return true end,
    _is_inkbridge_record = function() return true end,
    strong_etag = function(value) return type(value) == "string" and value:sub(1, 1) == '"' end,
}
local server = { url = "books", type = "webdav" }
local cloud_book = { id = id }
local cloud_row = { book_id = id, server = server, item = {
    text = "A.01234567.InkBridge.txt", url = "books/A.01234567.InkBridge.txt",
} }
local result
Library.delete_cloud({ server = server }, cloud_book, cloud_row, function(ok) result = ok end)
check("缺少强 ETag 时不删云端记录", result == false)
cloud_book.id = other_id
result = nil
Library.delete_cloud({ server = server }, cloud_book, cloud_row, function(ok) result = ok end)
check("完整书籍身份不匹配时拒绝删除", result == false)
package.loaded["inkbridge_webdav"] = old_webdav

local old_lfs, old_registry = package.loaded["libs/libkoreader-lfs"], package.loaded["document/documentregistry"]
old_ui = package.loaded["ui/uimanager"]
local queued, closed = {}, 0
local tree = {
    ["/books"] = { ".", "..", ".hidden.epub", "A.epub", "folder", "A.sdr", "alias", "A.01234567.InkBridge.txt", "notes.log", "unsupported.pdb" },
    ["/books/folder"] = { "B.TXT", "deeper", "unreadable" },
    ["/books/folder/deeper"] = { "C.pdf" },
}
local modes = { ["/books"] = "directory", ["/books/folder"] = "directory",
    ["/books/folder/deeper"] = "directory", ["/books/folder/unreadable"] = "directory",
    ["/books/alias"] = "link", ["/current"] = "directory" }
modes["/books/A.sdr"] = "directory"
tree["/books/A.sdr"] = { "Hidden.epub" }
local file_stats, link_stats = 0, 0
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function(path)
        if not modes[path] then file_stats = file_stats + 1 end
        return modes[path]
    end,
    symlinkattributes = function(path, key)
        link_stats = link_stats + 1
        if path == "/large/gone.txt" then return nil, "missing" end
        local mode = modes[path] or "file"
        if key == "mode" then return mode end
        local stat = key or {}
        stat.mode, stat.size, stat.modification = mode, #path, 1234
        return stat
    end,
    dir = function(path)
        if path:find("unreadable", 1, true) then error("denied") end
        local dir = { index = 0, close = function(self) if not self.closed then closed = closed + 1; self.closed = true end end }
        return function(state)
            state.index = state.index + 1
            return (tree[path] or {})[state.index]
        end, dir
    end,
}
package.loaded["document/documentregistry"] = {
    hasProvider = function(_, path) return not path:find("unsupported", 1, true) end,
}
local delayed = true
package.loaded["ui/uimanager"] = {
    nextTick = function(_, fn) delayed = false; queued[#queued + 1] = fn end,
    scheduleIn = function(_, delay, fn)
        delayed = delayed and delay > 0
        queued[#queued + 1] = fn
    end,
    unschedule = function(_, fn)
        for i = #queued, 1, -1 do if queued[i] == fn then table.remove(queued, i) end end
    end,
}
local function drain() while #queued > 0 do table.remove(queued, 1)() end end
local local_result
Library.scanLocal("/books", function(...) local_result = { ... } end)
check("本地扫描先让出UI不阻塞首次显示", local_result == nil and #queued == 1)
drain()
check("本地扫描含未阅读过的根目录与子目录书籍", local_result and local_result[1]
    and #local_result[2] == 3 and local_result[2][1].file == "/books/A.epub"
    and local_result[2][3].file == "/books/folder/deeper/C.pdf")
check("本地扫描过滤隐藏项同步记录不支持文件及符号链接", #local_result[2] == 3)
check("文件夹清单隐藏KOReader书籍伴随目录", #local_result[4] == 4)
check("子目录权限失败保留其余书籍并报告", local_result[3] == 1 and closed == 3)
local_result = nil
check("正常与拒绝访问的目录均让出输入时间", delayed)
check("扫描文件只取一次不跟随链接的属性", link_stats == 11 and file_stats == 0)
tree["/large"], modes["/large"] = {}, "directory"
for i = 1, 250 do tree["/large"][i] = i .. ".txt" end
local cancel = Library.scanLocal("/large", function(...) local_result = { ... } end)
table.remove(queued, 1)()
local late = queued[1]
check("大目录分批扫描且仅挂一个续批", delayed and #queued == 1 and not local_result)
cancel(); cancel()
check("取消后立即撤销续批", #queued == 0)
if late then late() end
drain()
check("离开书库取消扫描并关闭目录句柄", local_result == nil and closed == 4)
Library.scanLocal("/large", function(...) local_result = { ... } end); drain()
check("重新打开大目录后完整读取", local_result and local_result[1] and #local_result[2] == 250)
do
    local files = local_result[2]
    local copy = Library.localCatalog(files)
    check("默认归集不改输入", copy[1] ~= files[1] and files[1].local_records == nil)
    local owned = Library.localCatalog(files, {}, nil, nil, true)
    check("独占新扫描直接补记录且各书互相隔离", owned == files and owned[1] == files[1]
        and owned[1].local_records ~= owned[2].local_records and #owned[1].cloud_records == 0)
    local open, mem, reads, closes, vm = io.open, "MemAvailable: 46080 kB", 0, 0
    io.open = function(path, ...)
        if path == "/proc/vmstat" then
            if not vm then return nil end
            return { read = function() reads = reads + 1; return vm end, close = function() closes = closes + 1 end }
        end
        if path ~= "/proc/meminfo" then return open(path, ...) end
        if not mem then return nil end
        return { read = function() reads = reads + 1; return mem end, close = function() closes = closes + 1 end }
    end
    local_result = nil
    local before, calls = closed, 0
    local stop = Library.scanLocal("/large", function(...) calls = calls + 1; local_result = {...} end)
    table.remove(queued, 1)()
    check("45 MiB 边界允许一批", #queued == 1 and not local_result)
    mem = "MemFree: 18000 kB\nInactive(file): 9000 kB\nCached: 120000 kB"
    drain(); stop(true)
    check("旧内核低内存停止，释放句柄且不归集部分结果", calls == 1 and closed == before + 1 and #queued == 0
        and not local_result[1] and local_result[2]:find("内存不足") and not local_result[4] and not local_result[5])
    mem = "MemAvailable: 46079 kB\nMemFree: 90000 kB\nInactive(file): 50000 kB"
    Library.scanLocal("/large", function(...) local_result = {...} end); drain()
    check("优先按系统可用内存判断并关闭读取句柄", not local_result[1] and closed == before + 1 and reads == closes)
    mem = nil
    Library.scanLocal("/large", function(...) local_result = {...} end); drain()
    check("无 proc 文件系统仍能扫描", local_result[1] and #local_result[2] == 250)
    local old_kernel = dofile("inkbridge.koplugin/inkbridge_library.lua")
    mem = "MemFree: 20000 kB\nInactive(file): 60000 kB"
    vm = "nr_free_pages 1000\nnr_inactive_file 1000\n"
    old_kernel.scanLocal("/large", function(...) local_result = {...} end); drain()
    check("旧内核逐批读取页计数，水位下降即停", not local_result[1] and local_result[2]:find("内存不足"))
    vm = "nr_free_pages 90000\nnr_inactive_file 10000\n"
    old_kernel.scanLocal("/large", function(...) local_result = {...} end); drain()
    check("页计数恢复后允许手动重试", local_result[1] and #local_result[2] == 250)
    mem, vm = "MemFree: 10000 kB\nInactive(file): 10000 kB", "nr_free_pages 90000\n"
    old_kernel.scanLocal("/large", function(...) local_result = {...} end); drain()
    check("页计数不全时回退并关闭全部句柄", not local_result[1] and reads == closes)
    io.open = open
end
tree["/large"] = { "Z.txt", "gone.txt", "b.txt", "a.txt", "D.txt" }
Library.scanLocal("/large", function(...) local_result = { ... } end); drain()
local ordered = {}
for i, book in ipairs(local_result[2]) do ordered[i] = book.title end
check("本地排序忽略大小写且保留原名", table.concat(ordered, ",") == "a.txt,b.txt,D.txt,Z.txt")
check("本地扫描预存排序键", local_result[2][1]._sort_key == local_result[2][1].title:lower())
check("扫描跳过刚消失的文件，保留大小与修改时间", #local_result[2] == 4
    and local_result[2][1].size == #"/large/a.txt" and local_result[2][1].modification == 1234)
do
    local files = local_result[2]
    local books = Library.localCatalog(files)
    local rows = Library.entries(books, nil, "/large", nil, { mode = "folders", sort = "name" })
    local retained = #rows == #files
    for i, row in ipairs(rows) do
        retained = retained and row.book == books[i] and row.title == files[i].title
            and row.book._sort_key == files[i].title:lower()
    end
    check("本地扫描经过归集和文件夹列表后保留原名及排序键", retained)
    -- 用不同于标题的键区分直接复用与重新转小写，另留一本走无键回退。
    files[4]._sort_key, files[1]._sort_key = "0.txt", nil
    rows = Library.entries(Library.localCatalog(files), nil, "/large", nil, { mode = "all", sort = "name" })
    check("全部书籍优先使用扫描键，缺键时按标题排序", rows[1].title == "Z.txt" and rows[2].title == "a.txt")
end
Library.scanLocal("/missing", function(...) local_result = { ... } end); drain()
check("本地目录失效有明确错误", local_result and local_result[1] == false)
local settings = {}
G_reader_settings = { readSetting = function(_, key) return settings[key] end,
    saveSetting = function(_, key, value) settings[key] = value end }
check("未配置时采用当前文件管理器目录", Library.localRoot({ ui = { file_chooser = { path = "/current" } } }) == "/current")
settings.home_dir = "/books"
do
    local data = { source="local", directory="books", root="/books", folders={{path="/books", depth=0}} }
    local made = 0
    package.loaded["libs/libkoreader-lfs"].mkdir = function(path)
        made = made + 1
        return path == "/books/小说" and made == 1
    end
    for _, name in ipairs({"..", "a/b", "a\\b", "test.sdr", ".hidden", "   ", "x\0y"}) do
        check("拒绝不安全目录名", not Library.createFolder({},data,name) and made==0)
    end
    data.source = "webdav"
    check("云书库不能创建目录", not Library.createFolder({},data,"小说") and made==0)
    data.source = "local"
    check("创建成功更新目录清单", Library.createFolder({},data,"小说")=="books/小说" and #data.folders==2)
    check("创建失败不添加重复项", not Library.createFolder({},data,"小说") and #data.folders==2)
    data.directory = "books/小说"
    modes["/books/小说"] = "link"
    check("目录替换成符号链接时拒绝", not Library.createFolder({},data,"小说") and made==2)
    data.folders[2].depth = 5
    modes["/books/小说"] = "directory"
    check("五层目录拒绝继续创建", not Library.createFolder({},data,"小说") and made==2)
    local books = { {file="/books/小说/a[1].txt",title="A[1].txt",size=100},
        {file="/other/local.txt",remote={path="/books/小说/b.txt",item={filesize="200"}},title="B.txt"} }
    local function entries(options) return Library.entries(books,data.folders,"/books",nil,options) end
    check("目录计数包含云书且选择远端路径", entries{mode="folders"}[1].count==2)
    check("搜索特殊字符按字面量匹配", entries{query="a[1]"}[1].book==books[1])
    check("搜索目录不混入下级全部书籍", #entries{query="小说"}==1 and entries{query="小说"}[1].is_folder)
    check("大小排序使用云端实际大小", entries{mode="all",sort="size"}[1].book==books[2])
end
check("本地主目录优先于临时浏览目录", Library.localRoot({ ui = { file_chooser = { path = "/current" } } }) == "/books")
settings[Library.LOCAL_KEY] = "/current"
check("独立书库目录优先且不覆盖主目录", Library.localRoot({}) == "/current" and settings.home_dir == "/books")
settings[Library.LOCAL_KEY] = "/missing"
check("已选书库目录失效时不能悄悄切到其他目录", Library.localRoot({}) == "/missing")

local identified = 0
local files = { { file = "/books/A.epub", title = "A.epub" }, { file = "/books/B.epub", title = "B.epub" } }
local cached = {
    { file = "/books/A.epub", book_id = id, records = { { text = "valid" } } },
    { file = "/outside/C.epub", book_id = other_id, records = { { text = "outside" } } },
}
local locals = Library.localCatalog(files, cached, nil, function() identified = identified + 1; return id end)
check("本地书目只取选定目录不混入历史缓存", #locals == 2 and #locals[1].local_records == 1)
check("未阅读书籍不预先计算身份", identified == 1)
locals = Library.localCatalog(files, cached, { { book_id = other_id, title = "A.epub" } }, function() return id end)
check("本地云端同名不同身份不能合并", #locals == 2 and #locals[1].cloud_records == 0)
locals = Library.localCatalog(files, cached, { { book_id = id } }, function(path) return path == files[1].file and id or other_id end)
check("本地云端记录只按完整身份归组", #locals[1].cloud_records == 1 and #locals[2].cloud_records == 0)
locals = Library.localCatalog(files, { { file = files[1].file, book_id = other_id,
    records = { { text = "old version" } } } }, nil, function() return id end)
check("本地文件换版后不显示旧身份缓存", #locals[1].local_records == 0)
local view_books = {
    { file = "/books/A.epub", title = "A.epub", modification = 1 },
    { file = "/books/B.epub", title = "B.epub", modification = 20 },
    { file = "/books/fiction/C.epub", title = "C.epub" },
    { file = "/books/fiction/deep/D.epub", title = "D.epub" },
}
local dirs = { { path = "/books/fiction" }, { path = "/books/empty" } }
local entries, current = Library.entries(view_books, dirs, "/books", nil, { mode = "folders", sort = "name" })
check("文件夹列表在书籍之前且保留空目录", #entries == 4 and entries[1].title == "empty"
    and entries[2].title == "fiction" and entries[3].book == view_books[1])
check("目录层级统一根路径斜杠", current == "books")
entries = Library.entries(view_books, dirs, "/books/", "/books/fiction/", { mode = "folders", sort = "name" })
check("进入子目录仅显示直接子项不扁平化", #entries == 2 and entries[1].title == "deep"
    and entries[2].book == view_books[3])
entries = Library.entries(view_books, dirs, "/books", "books/empty", { mode = "folders", sort = "name" })
check("空文件夹不混入其他书目", #entries == 0)
entries, current = Library.entries(view_books, dirs, "/books", "/books-other", { mode = "folders", sort = "name" })
check("无效当前路径回根目录且不混同路径前缀", current == "books" and #entries == 4)
do
    local rows = Library.entries({ { file = "/books/A.txt", title = "A.txt" },
        { file = "books/sub/B.txt", title = "B.txt" }, { file = "//books/sub/deep/C.txt", title = "C.txt" },
        { file = "/books-other/X.txt", title = "X.txt" } }, { { path = "/books/sub/" } },
        "/books/", nil, { mode = "folders", sort = "name" })
    check("同前缀目录不混入，深层书只按直接子目录计数", #rows == 2 and rows[1].path == "books/sub"
        and rows[1].count == 2 and rows[2].path == "/books/A.txt")
    rows = Library.entries(view_books, {}, "/", nil, { mode = "folders", sort = "name" })
    check("文件系统根目录合并同一子目录", #rows == 1 and rows[1].path == "books" and rows[1].count == 4)
end
check("目录上级不越过书库根", Library.parentFolder("books/fiction/deep", "/books") == "books/fiction"
    and Library.parentFolder("books", "/books") == "books")
entries = Library.entries(view_books, dirs, "/books", nil, { mode = "all", sort = "descending" })
check("全部书籍可跨层按名称降序排列", #entries == 4 and entries[1].title == "D.epub")
entries = Library.entries(view_books, dirs, "/books", nil, { mode = "all", sort = "modified" })
check("按真实文件修改时间排序", entries[1].title == "B.epub")
do
    local rows = Library.entries({{title="a",file="/b/z"},{title="A",file="/b/a"},
        {title="Z",file="/b/d"}}, {}, "/b", "/b", {mode="all",sort="descending"})
    check("降序同名忽略大小写后仍按路径升序", rows[1].title=="Z" and rows[2].path=="/b/a" and rows[3].path=="/b/z")
end
entries = Library.entries({ { file = "/local/Other.epub", title = "Remote.epub",
    remote = { path = "book/sub/Remote.epub" } } }, {}, "/book", nil, { mode = "folders", sort = "name" })
check("WebDAV目录层级使用远端路径而非本地副本", #entries == 1 and entries[1].is_folder
    and entries[1].path == "book/sub")
entries = Library.entries({ { file = "/books/one/A.epub", title = "A.epub" },
    { file = "/books/two/A.epub", title = "A.epub" } }, {}, "/books", nil, { mode = "all", sort = "name" })
check("不同文件夹的同名书籍均保留", #entries == 2 and entries[1].path ~= entries[2].path)
check("默认按文件夹和标准列表显示", Library.viewOptions().mode == "folders"
    and Library.viewOptions().density == "normal" and Library.viewOptions().sort == "name")
Library.setViewOption("density", "large")
check("列表调整独立持久化不覆盖来源目录", Library.viewOptions().density == "large"
    and settings[Library.LOCAL_KEY] == "/missing")
settings[Library.VIEW_KEY] = { mode = "broken", density = false, sort = {} }
check("损坏的列表设置安全回退", Library.viewOptions().mode == "folders"
    and Library.viewOptions().density == "normal" and Library.viewOptions().sort == "name")
package.loaded["libs/libkoreader-lfs"], package.loaded["document/documentregistry"] = old_lfs, old_registry
package.loaded["ui/uimanager"] = old_ui

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
