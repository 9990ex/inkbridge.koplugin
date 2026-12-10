-- WebDAV 整书下载及来源绑定。设置只记录来源地址、账号和路径，不复制密码。
local Download = { KEY = "inkbridge_library_downloads", TIMEOUT = 300 }
local serial = 0

local function origin(server)
    return { address = server.address, username = server.username or "", url = server.url or "" }
end

local function same_origin(a, b)
    return type(a) == "table" and type(b) == "table" and a.address == b.address
        and (a.username or "") == (b.username or "") and (a.url or "") == (b.url or "")
end

local function records()
    local saved = G_reader_settings:readSetting(Download.KEY)
    return type(saved) == "table" and saved or {}
end

local function identity(file)
    local lfs = require("libs/libkoreader-lfs")
    if lfs.symlinkattributes(file, "mode") ~= "file" then return end
    local stat = lfs.attributes(file)
    local ok, id = pcall(require("inkbridge_state").book_id, file)
    if not stat or not ok or type(id) ~= "string" or #id ~= 32 or id:find("[^%x]") then return end
    return { file = file, id = id, size = stat.size, modification = stat.modification, change = stat.change }
end

-- 只认成功下载的来源绑定；不凭同名把不同服务器/目录/版本的书标成已下载。
function Download.bindings(server, remote_books)
    local result, saved = {}, records()
    for _, remote in ipairs(remote_books or {}) do
        local remote_size = remote.item and tonumber(remote.item.filesize)
        local remote_modification = remote.item and tonumber(remote.item.modification)
        for _, row in ipairs(saved) do
            if type(row) == "table" and row.path == remote.path and same_origin(row.origin, server) then
                -- 旧绑定没有云端修改时间，仍可用书目大小和本地身份核对。
                if (not remote_size or row.size == remote_size)
                        and (not remote_modification or not row.remote_modification
                            or row.remote_modification == remote_modification) then
                    local now = type(row.file) == "string" and identity(row.file)
                    if now and now.id == row.id and now.size == row.size
                            and now.modification == row.modification and now.change == row.change
                            and require("inkbridge_library").sameFormat(row.file, remote.title) then
                        result[remote.path] = row.file
                    end
                end
                break
            end
        end
    end
    return result
end

function Download.root(plugin)
    return require("inkbridge_library").localRoot(plugin)
        or require("apps/filemanager/filemanagerutil").getDefaultDir()
end

local function components(path)
    if type(path) ~= "string" or path == "" or path:find("\\", 1, true) then return end
    local result = {}
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." or part:sub(1, 1) == "." or part:find(":", 1, true)
                or part:find('[%z\1-\31\127<>"|?*]') or part:find("[ .]$") then return end
        result[#result + 1] = part
    end
    return #result > 0 and result or nil
end

local function destination(server, remote, root)
    local WebDAV = require("inkbridge_webdav")
    if type(remote) ~= "table" or not WebDAV._is_safe_remote_path(remote.path) then return end
    local path = remote.path:gsub("^/+", "")
    local base = (server.url or ""):gsub("^/+", ""):gsub("/+$", "")
    if base ~= "" then
        if path:sub(1, #base + 1) ~= base .. "/" then return end
        path = path:sub(#base + 2)
    end
    local parts = components(path)
    if not parts or parts[#parts] ~= remote.title then return end
    local lfs = require("libs/libkoreader-lfs")
    if type(root) ~= "string" or lfs.symlinkattributes(root, "mode") ~= "directory" then
        return nil, "本地书库目录无效，请先选择可写的本地目录。"
    end
    local folder = root:gsub("/+$", "")
    local directories = { root }
    -- 逐层创建，并拒绝经符号链接逃逸到书库之外。
    for i = 1, #parts - 1 do
        folder = folder .. "/" .. parts[i]
        local mode = lfs.symlinkattributes(folder, "mode")
        if not mode then
            if not lfs.mkdir(folder) then return nil, "无法创建本地书籍子目录。" end
        elseif mode ~= "directory" then return nil, "本地同名目录被占用或为符号链接。" end
        directories[#directories + 1] = folder
    end
    local name = parts[#parts]
    local stem, ext = name:match("^(.*)(%.[^%.]+)$")
    stem, ext = stem or name, ext or ""
    for n = 0, 999 do
        local file = folder .. "/" .. (n == 0 and name or (stem .. " (" .. n .. ")" .. ext))
        if not lfs.symlinkattributes(file) then return file, nil, folder, directories end
    end
    return nil, "同名文件过多，请整理本地目录。"
end

function Download.start(plugin, book, root, done, guard, progress)
    local Library = require("inkbridge_library")
    local WebDAV = require("inkbridge_webdav")
    local lfs = require("libs/libkoreader-lfs")
    local UI = require("ui/uimanager")
    local source = plugin.server
    if Download.running then done(false, "已有书籍正在下载，请稍候。") return end
    if type(source) ~= "table" or source.type ~= "webdav" then done(false, "尚未设置 WebDAV 书库目录。") return end
    if not require("ui/network/manager"):isConnected() then done(false, "当前离线，请联网后重试。") return end
    local server = {}; for key, value in pairs(source) do server[key] = value end
    local remote = book.remote
    local file, err, folder, directories = destination(server, remote, root)
    if not file then done(false, err or "云端书籍路径无效，未下载。") return end
    local tempdir
    for _ = 1, 100 do
        serial = serial + 1
        local candidate = folder .. "/.inkbridge-download-" .. os.time() .. "-" .. serial
        if lfs.mkdir(candidate) then tempdir = candidate; break end
    end
    if not tempdir then done(false, "无法创建独立下载暂存目录。") return end
    local time = require("ui/time")
    local deadline = time.now() + time.s(Download.TIMEOUT)
    local stage, active, stopping, cancel_worker = tempdir .. "/book.part", true
    local function cleanup() os.remove(stage); lfs.rmdir(tempdir) end
    local function finish(ok, message)
        if not active then return end
        active, Download.running = false, nil
        cleanup()
        done(ok, message, ok and file or nil)
    end
    local function valid()
        if not active or stopping or not Library.same_target(server, plugin.server) or (guard and not guard()) then return false end
        for _, directory in ipairs(directories) do
            if lfs.symlinkattributes(directory, "mode") ~= "directory" then return false end
        end
        return true
    end
    local function report(bytes, total)
        if active and not stopping and progress and valid() then progress(bytes, total) end
    end
    Download.running = true
    UI:nextTick(function()
        if not active then return end
        if not valid() then finish(false, "书库目标已变化，已取消下载。") return end
        local called = pcall(function()
            cancel_worker = require("inkbridge_download_worker").start(function(report_progress)
                local result
                WebDAV.download_file(Library.client(plugin, server), remote.path, stage,
                    function(ok, message) result = { ok, message } end,
                    { size = remote.item and remote.item.filesize, deadline = deadline,
                        valid = function() return time.now() < deadline end, progress = report_progress,
                        flush_progress = true })
                if not result then return false, "网络调度未执行，请联网后重试。" end
                return result[1], result[2]
            end, function(ok, message)
                local handled = pcall(function()
                    if not active then cleanup(); return end
                    if stopping then finish(false, stopping) return end
                    if not ok then finish(false, message) return end
                    if time.now() >= deadline then finish(false, "下载超时，未保存书籍，请重试。") return end
                    if not valid() then finish(false, "书库目标已变化，未保存下载。") return end
                    local snapshot = identity(stage)
                    if not snapshot then finish(false, "无法核验下载文件，未保存书籍。") return end
                    if time.now() >= deadline or not valid() then finish(false, "下载已超时或目标已变化，未保存书籍。") return end
                    if lfs.symlinkattributes(file) then finish(false, "本地目标已被其他文件占用，未覆盖，请重试。") return end
                    local published, publish_err = require("inkbridge_fileio").publish_new(stage, file)
                    if not published then finish(false, publish_err or "无法安全保存下载文件，请检查目录权限。") return end
                    snapshot = identity(file)
                    if not snapshot then finish(false, "书籍已保存，但身份核验失败：" .. file) return end
                    snapshot.origin, snapshot.path = origin(server), remote.path
                    snapshot.remote_modification = remote.item and tonumber(remote.item.modification)
                    local updated = {}
                    for _, row in ipairs(records()) do
                        if type(row) == "table" and not (row.path == remote.path and same_origin(row.origin, server)) then
                            updated[#updated + 1] = row
                        end
                    end
                    updated[#updated + 1] = snapshot
                    local saved = pcall(G_reader_settings.saveSetting, G_reader_settings, Download.KEY, updated)
                    if not saved then finish(false, "书籍已保存，但下载标识保存失败：" .. file) return end
                    book.file, book.id = file, snapshot.id
                    -- 未下载时可按名称暂挂记录，下载后只保留完整身份相符的记录。
                    local cloud_records = {}
                    for _, row in ipairs(book.cloud_records or {}) do
                        if row.book_id == snapshot.id then cloud_records[#cloud_records + 1] = row end
                    end
                    book.cloud_records = cloud_records
                    book.cloud_id = #cloud_records > 0 and snapshot.id or nil
                    finish(true, "已下载到：\n" .. file)
                end)
                if not handled then finish(false, "下载结果处理失败，请刷新书库核对。") end
            end, { deadline = deadline, valid = valid, stage_path = stage,
                total_bytes = remote.item and tonumber(remote.item.filesize), progress = progress and report })
        end)
        if not called then finish(false, "下载失败，请刷新书目后重试。") end
    end)
    return function()
        if not active or stopping then return end
        stopping = "下载已取消。"
        if cancel_worker then cancel_worker(stopping) else finish(false, stopping) end
    end
end

return Download
