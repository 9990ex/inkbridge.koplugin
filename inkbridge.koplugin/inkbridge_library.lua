local History = require("inkbridge_home_history")
local Life = require("inkbridge_lifecycle")
local Library = {}
Library.SERVER_KEY = "inkbridge_library_webdav_server"
Library.LOCAL_KEY = "inkbridge_library_local_folder"
Library.VIEW_KEY = "inkbridge_library_view"

function Library.viewOptions()
    local saved = G_reader_settings:readSetting(Library.VIEW_KEY)
    saved = type(saved) == "table" and saved or {}
    return {
        mode = saved.mode == "all" and "all" or "folders",
        density = saved.density == "compact" and "compact" or saved.density == "large" and "large" or "normal",
        sort = (saved.sort == "descending" or saved.sort == "modified" or saved.sort == "size") and saved.sort or "name",
    }
end

function Library.setViewOption(key, value)
    local options = Library.viewOptions()
    options[key] = value
    G_reader_settings:saveSetting(Library.VIEW_KEY, options)
end

-- 切换目录时保留插件的下载暂存等接口，不改动原插件的服务器配置。
function Library.client(plugin, server)
    return setmetatable({ server = server }, { __index = plugin })
end

-- 同目录名不等于同服务器；账号不同也可能对应完全不同的根目录。
function Library.same_target(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for _, key in ipairs({ "type", "address", "url", "username", "password" }) do
        if (a[key] or "") ~= (b[key] or "") then return false end
    end
    return true
end

-- 默认使用用户已设置的书库目录或当前文件管理器目录，不猜测设备路径。
function Library.localRoot(plugin)
    local settings = G_reader_settings
    local configured = settings:readSetting(Library.LOCAL_KEY)
    if type(configured) == "string" and configured ~= "" then return configured end
    local chooser = plugin.ui and plugin.ui.file_chooser
    local candidates = {
        settings:readSetting("home_dir") or false,
        chooser and chooser.path or false,
        settings:readSetting("lastdir") or false,
    }
    local lfs = require("libs/libkoreader-lfs")
    for _, path in ipairs(candidates) do
        if type(path) == "string" and lfs.attributes(path, "mode") == "directory" then return path end
    end
end

function Library.pickLocalFolder(plugin, done)
    local root = Library.localRoot(plugin)
    if not root or require("libs/libkoreader-lfs").attributes(root, "mode") ~= "directory" then
        root = require("apps/filemanager/filemanagerutil").getDefaultDir()
    end
    require("ui/uimanager"):show(require("ui/widget/pathchooser"):new{
        title = "长按选择本地书库目录",
        path = root,
        select_directory = true, select_file = false, show_files = false,
        onConfirm = function(path)
            if require("libs/libkoreader-lfs").attributes(path, "mode") ~= "directory" then
                done(false, "本地目录已移动或无法访问。")
                return
            end
            G_reader_settings:saveSetting(Library.LOCAL_KEY, path)
            done(true, path)
        end,
    })
end

function Library.target(plugin)
    local server = G_reader_settings and G_reader_settings:readSetting(Library.SERVER_KEY)
    if type(server) == "table" and server.type == "webdav" then return server end
    return nil
end

function Library.pickFolder(plugin, done)
    local WebDAV = require("inkbridge_webdav")
    return WebDAV.pick_folder(plugin, function(server)
        if type(server) ~= "table" or server.type ~= "webdav" then
            done(false, "书库目录必须是 WebDAV 目录。")
            return
        end
        G_reader_settings:saveSetting(Library.SERVER_KEY, server)
        done(true, server)
    end)
end

local function full_id(id)
    return type(id) == "string" and #id == 32 and not id:find("[^%x]")
end

local function basename(path)
    return path:match("([^/\\]+)$") or path
end

local BOOK_EXT = {
    epub = true, pdf = true, djvu = true, mobi = true, azw = true, azw3 = true,
    cbz = true, cbt = true, docx = true, rtf = true, html = true, htm = true,
    txt = true, xps = true, fb2 = true, pdb = true, chm = true, md = true,
    prc = true, odt = true,
}

local function book_file(name)
    if type(name) ~= "string" or name:find(".InkBridge.", 1, true)
            or name:sub(1, 10) == "InkBridge-" then return false end
    local lower = name:lower()
    local ext = lower:match("%.([%w]+)$")
    return ext and BOOK_EXT[ext] == true or false, lower
end

local function visible_folder(name)
    return type(name) == "string" and name:sub(1, 1) ~= "."
        and name:gsub("/+$", ""):lower():sub(-4) ~= ".sdr"
end

local function readProc(path)
    local f = io.open(path, "r")
    if not f then return "" end
    local text = f:read(1024) or ""
    f:close()
    return text
end

-- KPW3 读取 meminfo 约 17 ms；确认没有 MemAvailable 后改读相同的两项页计数。
-- 只记系统页大小，每次都重新读取水位。页大小或计数不可用则回退。
local page_kib
local function lowMemory()
    if page_kib then
        local vm = readProc("/proc/vmstat")
        local free = tonumber(vm:match("nr_free_pages%s+(%d+)"))
        local inactive = tonumber(vm:match("nr_inactive_file%s+(%d+)"))
        if free and inactive then return (free + inactive) * page_kib < 45 * 1024 end
        page_kib = false
    end
    local text = readProc("/proc/meminfo")
    local available = tonumber(text:match("MemAvailable:%s*(%d+)"))
    if not available then
        local free = tonumber(text:match("MemFree:%s*(%d+)"))
        local inactive = tonumber(text:match("Inactive%(file%):%s*(%d+)"))
        if free and inactive then
            available = free + inactive
            if page_kib == nil then
                local ok, bytes = pcall(function()
                    local ffi = require("ffi")
                    ffi.cdef[[int getpagesize(void);]]
                    return ffi.C.getpagesize()
                end)
                page_kib = ok and bytes >= 1024 and bytes / 1024 or false
            end
        end
    end
    return available and available < 45 * 1024
end

-- 每批最多读 100 个条目，向 UI 让出执行权；不跟随符号链接，不读取正文或联网。
function Library.scanLocal(root, done, options)
    local lfs = require("libs/libkoreader-lfs")
    local UI = require("ui/uimanager")
    options = options or {}
    local active, iterator, directory = true
    local prefix, stat = nil, {}
    local folders, index, books, skipped, entries = { { path = root, depth = 0 } }, 1, {}, 0, 0
    -- 分批扫描时每条路径只转换一次，避免排序比较时反复转换长路径。
    local keys = {}
    local step
    local function close_dir()
        if directory then pcall(function() directory:close() end) end
        iterator, directory = nil, nil
    end
    local function finish(ok, message, memory_low)
        if not active then return end
        active = false
        UI:unschedule(step)
        close_dir()
        if memory_low or lowMemory() then
            -- 内存不足时也不对部分结果排序、归集或建表。
            books, folders, keys = nil, nil, nil
            done(false, "可用内存不足，已停止扫描。请关闭书籍或缩小书库范围后重试。", skipped)
            return
        end
        if ok then table.sort(books, function(a, b) return keys[a] < keys[b] end) end
        keys = nil
        -- 第五项仅在失败/停止时提供部分书目；已有调用方不受影响。
        done(ok, ok and books or message, skipped, folders, not ok and books or nil)
    end
    -- nextTick 连续续排会耗尽任务队列，输入轮询要等整轮扫描结束。
    -- 打开目录、跳过失效目录也占用预算，避免大量空目录拖住单批。
    local function read_one()
        local folder = folders[index]
        if not iterator then
            if not folder then return true end
            if lfs.attributes(folder.path, "mode") ~= "directory" then
                if index == 1 then return false, "本地书库目录已移动或无法访问。" end
                skipped, index = skipped + 1, index + 1
                return
            end
            local ok, iter, dir = pcall(lfs.dir, folder.path)
            if not ok then
                if index == 1 then return false, "无法读取本地书库目录。" end
                skipped, index = skipped + 1, index + 1
                return
            end
            iterator, directory = iter, dir
            prefix = folder.path:gsub("/+$", "") .. "/"
        end
        local ok, name = pcall(iterator, directory)
        if not ok then
            if index == 1 then return false, "无法完整读取本地书库目录。" end
            skipped = skipped + 1
        end
        if not ok or not name then close_dir(); index = index + 1; return end
        entries = entries + 1
        if entries > 50000 then return false, "目录条目过多，请选择范围更小的书籍文件夹。" end
        if name:sub(1, 1) ~= "." then
            local path = prefix .. name
            -- 同一次 lstat 读取类型、大小和时间；文件消失时不能沿用上一项的属性。
            local attr = lfs.symlinkattributes(path, stat)
            local mode = attr and attr.mode
            if mode == "directory" and visible_folder(name) then
                if folder.depth < 5 then
                    folders[#folders + 1] = { path = path, depth = folder.depth + 1 }
                else skipped = skipped + 1 end
            elseif mode == "file" then
                local supported, lower = book_file(name)
                if not supported or not require("document/documentregistry"):hasProvider(path) then return end
                books[#books + 1] = { file = path, title = name, _sort_key = lower, size = attr.size,
                    modification = attr.modification }
                keys[books[#books]] = path:lower()
            end
        end
    end
    local delay = 0.01
    step = function()
        if not active then return end
        if lowMemory() then finish(false, nil, true); return end
        if options.is_current and not options.is_current() then
            finish(false, "本地书库目录已变化，请重新扫描。"); return
        end
        for _ = 1, 100 do
            local ok, completed, message = pcall(read_one)
            if not ok then finish(false, "读取本地书库失败，请重试。"); return end
            if completed ~= nil then finish(completed, message); return end
            if not active then return end
        end
        if options.progress then
            options.progress({ books = #books, folders = index - 1, skipped = skipped })
        end
        if active then UI:scheduleIn(delay, step) end
    end
    UI:scheduleIn(delay, step)
    return function(notify)
        if not active then return end
        if notify then finish(false, "已停止扫描，结果不完整。"); return end
        keys, books, folders = nil, nil, nil
        active = false
        UI:unschedule(step)
        close_dir()
    end
end

-- 本地书目只来自选定目录；缓存、阅读历史和云端同名文件不能凭空增加书目。
function Library.localCatalog(files, cached, remote, identify, adopt_scan)
    -- 仅界面刚完成的独占扫描结果可原地补记录；其他调用仍创建独立副本。
    local books, by_file, by_id = adopt_scan and files or {}, {}, {}
    for i, file in ipairs(files) do
        local book = adopt_scan and file or { file = file.file, title = file.title, _sort_key = file._sort_key,
            modification = file.modification, size = file.size }
        book.local_records, book.cloud_records = {}, {}
        books[i], by_file[file.file] = book, book
    end
    for _, row in ipairs(cached or {}) do
        local book = type(row) == "table" and by_file[row.file]
        if book and type(row.records) == "table" then
            if not book.checked_id then
                local ok, id = pcall(identify, book.file)
                book.id, book.checked_id = ok and id or nil, true
                if full_id(book.id) then
                    by_id[book.id] = by_id[book.id] or {}
                    table.insert(by_id[book.id], book)
                end
            end
            if full_id(book.id) and book.id == row.book_id then
                for _, record in ipairs(row.records) do
                    if type(record) == "table" and type(record.text) == "string" then
                        book.local_records[#book.local_records + 1] = {
                            file = row.file, book_id = row.book_id, record = record,
                        }
                    end
                end
            end
        end
    end
    if remote and #remote > 0 then
        -- 只有手动读取云端记录时才为其余书籍计算身份，绝不按同名挂载记录。
        for _, book in ipairs(books) do
            if not book.checked_id then
                local ok, id = pcall(identify, book.file)
                book.id, book.checked_id = ok and id or nil, true
                if full_id(book.id) then
                    by_id[book.id] = by_id[book.id] or {}
                    table.insert(by_id[book.id], book)
                end
            end
        end
        for _, row in ipairs(remote) do
            for _, book in ipairs(by_id[row.book_id] or {}) do
                book.cloud_records[#book.cloud_records + 1] = row
            end
        end
    end
    return books
end

local function normalize_path(path)
    return (path or ""):gsub("^/+", ""):gsub("/+$", "")
end

local function inside(path, root)
    return root == "" or path == root or path:sub(1, #root + 1) == root .. "/"
end

function Library.parentFolder(path, root)
    path, root = normalize_path(path), normalize_path(root)
    local parent = path:match("^(.*)/[^/]+$") or ""
    return inside(parent, root) and parent or root
end

function Library.folderLabel(path, root)
    root, path = normalize_path(root), normalize_path(path)
    if path == root then return "根目录" end
    if root ~= "" and inside(path, root) then path = path:sub(#root + 2) end
    return "/" .. path
end

-- 仅在刚才扫描到的本地目录下创建一层，不递归建路径，不覆盖同名文件。
function Library.createFolder(plugin, data, name)
    local lfs = require("libs/libkoreader-lfs")
    if data.source ~= "local" or not data.root or data.root:sub(1, 1) ~= "/"
            or Library.localRoot(plugin) ~= data.root or data.loading or data.query or data.error then
        return nil, "书库已变化，请刷新后重试。"
    end
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" or #name > 255 or name:find('[%c/\\:*?"<>|]') or name:sub(-1) == "." or not visible_folder(name) then
        return nil, "请使用有效的文件夹名，不能以点开头、包含路径或使用 .sdr 后缀。"
    end
    local root, current = normalize_path(data.root), data.directory
    if not current or not inside(current, root) then return nil, "目录无效。" end
    local path, depth = "", nil
    for _, folder in ipairs(data.folders or {}) do
        if normalize_path(folder.path) == current then depth = folder.depth; break end
    end
    if not depth or depth >= 5 then return nil, "请选择已扫描且未达到五层上限的目录。" end
    for segment in current:gmatch("[^/]+") do
        path = path .. "/" .. segment
        if segment == "." or segment == ".." or lfs.symlinkattributes(path, "mode") ~= "directory" then
            return nil, "路径已变化或含符号链接，请重新选择目录。"
        end
    end
    path = path .. "/" .. name
    local ok, made = pcall(lfs.mkdir, path)
    if not ok or not made then return nil, "无法创建，请检查是否重名、存储已满或目录不可写。" end
    data.folders[#data.folders + 1] = { path = path, depth = depth + 1 }
    return normalize_path(path)
end

function Library.bookPath(book)
    if book.remote then return book.remote.path end
    return book.file or book.path
end

function Library.fileInfo(book)
    local item = book.remote and book.remote.item or {}
    if book.remote then return tonumber(item.filesize), tonumber(item.modification) end
    return tonumber(book.size), tonumber(book.modification)
end

function Library.sizeLabel(bytes)
    if not bytes or bytes < 0 then return end
    if bytes < 1024 then return bytes .. " B" end
    if bytes < 1048576 then return string.format("%.1f KB", bytes / 1024) end
    return string.format("%.1f MB", bytes / 1048576)
end

-- 从真实目录清单生成当前层级；同名的不同路径各自保留，空文件夹也可进入。
function Library.entries(books, folders, root, current, options)
    root, current = normalize_path(root), normalize_path(current or root)
    if not inside(current, root) then current = root end
    local entries, seen = {}, {}
    local query = options.query and options.query:lower()
    local function matches(name) return name:lower():find(query, 1, true) end
    local prefix = current == "" and "" or current .. "/"
    local function childPath(path)
        -- 常规路径只查下一处分隔符，避免对每本书做多次模式替换和捕获。
        if not path then return end
        if path:sub(-1) == "/" or path:sub(1, 2) == "//" then path = normalize_path(path) end
        local start = path:sub(1, 1) == "/" and 2 or 1
        local pos = start + #prefix
        if #path < pos or path:sub(start, pos - 1) ~= prefix then return end
        local slash = path:find("/", pos, true)
        if slash and slash > pos then return path:sub(start, slash - 1), true end
        return path:sub(start), false
    end
    local function folderEntry(child, has_book)
        if not child then return end
        if not seen[child] then
            seen[child] = { is_folder = true, path = child, title = basename(child), count = 0 }
            entries[#entries + 1] = seen[child]
        end
        if has_book then seen[child].count = seen[child].count + 1 end
    end
    if query then
        for _, folder in ipairs(folders or {}) do
            local path = normalize_path(folder.path or folder.url)
            if path ~= root and inside(path, root) and not seen[path] and matches(basename(path)) then
                seen[path] = true
                entries[#entries + 1] = { is_folder = true, path = path, title = basename(path) }
            end
        end
    elseif options.mode == "folders" then
        for _, folder in ipairs(folders or {}) do folderEntry(childPath(folder.path or folder.url), false) end
    end
    for _, book in ipairs(books or {}) do
        local path = Library.bookPath(book)
        if query then
            if matches(book.title) or matches(basename(path)) then
                entries[#entries + 1] = { book = book, title = book.title, path = path }
            end
        elseif options.mode == "all" then
            entries[#entries + 1] = { book = book, title = book.title, path = path }
        else
            local child, nested = childPath(path)
            if nested then folderEntry(child, true)
            elseif child then entries[#entries + 1] = { book = book, title = book.title, path = path } end
        end
    end
    if options.sort == "modified" or options.sort == "size" then
        for _, entry in ipairs(entries) do
            if entry.book then
                local size, modified = Library.fileInfo(entry.book)
                entry.rank = options.sort == "size" and (size or -1) or (modified or 0)
            end
        end
    end
    -- 标题只转换一次，临时键不随翻页列表保留。
    local keys = {}
    for _, entry in ipairs(entries) do keys[entry] = entry.book and entry.book._sort_key or entry.title:lower() end
    table.sort(entries, function(a, b)
        if a.is_folder ~= b.is_folder then return a.is_folder == true end
        if a.rank ~= b.rank then return a.rank > b.rank end
        local at, bt = keys[a], keys[b]
        if at == bt then return (a.path or "") < (b.path or "") end
        if options.sort == "descending" then return at > bt end
        return at < bt
    end)
    return entries, current
end

local function title_key(value)
    value = basename(value or ""):gsub("%.[^%.]+$", ""):lower()
    return value:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

local function suffix(value)
    return type(value) == "string" and value:lower():match("%.([%w]+)$") or nil
end

function Library.sameFormat(a, b)
    return suffix(a) == suffix(b)
end

local function matching_title(a, b)
    local left, right = suffix(a), suffix(b)
    return title_key(a) == title_key(b) and (not left or not right or left == right)
end

-- 来源条目始终独立；同内容不同路径不能共用可变的book对象。
local function bound_catalog(cached, remote, exists, identify, remote_books, bindings)
    local books, by_file, by_id = {}, {}, {}
    for _, source in ipairs(remote_books or {}) do
        local book = { title = source.title, path = source.path, remote = source, local_records = {}, cloud_records = {} }
        books[#books + 1] = book
        local binding = bindings[source.path]
        local snapshot = type(binding) == "table" and binding
        local file = snapshot and snapshot.file or binding
        if type(file) == "string" and Library.sameFormat(file, source.title) and (snapshot or exists(file)) then
            -- 下载模块刚核验过的快照仅用于本次组表，旧路径接口仍需自行核验。
            local ok, id
            if snapshot then
                ok, id = true, snapshot.id
                book.size, book.modification = snapshot.size, snapshot.modification
            else ok, id = pcall(identify, file) end
            if ok and full_id(id) then
                book.file, book.id = file, id
                by_file[file] = by_file[file] or {}
                by_file[file][#by_file[file] + 1] = book
                by_id[id] = by_id[id] or {}
                by_id[id][#by_id[id] + 1] = book
            end
        end
    end
    for _, row in ipairs(cached or {}) do
        for _, book in ipairs(by_file[row.file] or {}) do
            if book.id == row.book_id then
                for _, record in ipairs(row.records or {}) do
                    if type(record) == "table" and type(record.text) == "string" then
                        book.local_records[#book.local_records + 1] = { record = record, file = row.file, book_id = row.book_id }
                    end
                end
            end
        end
    end
    for _, row in ipairs(remote or {}) do
        local matches = by_id[row.book_id]
        if not matches then
            -- 没有本地身份时只接受唯一的名称候选；已知后缀必须相同。
            local candidate
            for _, book in ipairs(books) do
                if not book.id and not book.cloud_id and matching_title(book.title, row.title) then
                    if candidate then candidate = false; break end
                    candidate = book
                end
            end
            if candidate and full_id(row.book_id) then
                matches = { candidate }
                by_id[row.book_id] = matches
            end
        end
        for _, book in ipairs(matches or {}) do
            if not suffix(row.title) or Library.sameFormat(book.title, row.title) then
                book.cloud_id = row.book_id
                book.cloud_records[#book.cloud_records + 1] = row
            end
        end
    end
    return books
end

-- 缓存使用原路径和原记录对象作为删除凭据；书目按完整书籍 ID 合并。
function Library.catalog(hist, cached, remote, exists, identify, remote_books, bindings)
    if bindings then return bound_catalog(cached, remote, exists, identify, remote_books, bindings) end
    local books, by_id, visited = {}, {}, {}
    local function book_for(id, title, key)
        key = full_id(id) and id or key
        local book = by_id[key]
        if not book then
            book = { id = id, title = title, local_records = {}, cloud_records = {} }
            books[#books + 1], by_id[key] = book, book
        end
        return book
    end
    local local_by_file = {}
    local function add_file(file)
        if visited[file] then return end
        visited[file] = true
        if not exists(file) then return end
        local ok, id = pcall(identify, file)
        if not ok then id = nil end
        local book = book_for(id, basename(file), file)
        book.file = book.file or file
        local_by_file[file] = book
    end
    for _, row in ipairs(hist) do
        if type(row.file) == "string" and not row.dim then add_file(row.file) end
    end
    for _, remote_book in ipairs(remote_books or {}) do
        local key = "remote:" .. remote_book.path
        local book
        for _, existing in ipairs(books) do
            if not existing.remote and matching_title(existing.title, remote_book.title) then
                book = existing
                break
            end
        end
        book = book or book_for(nil, remote_book.title, key)
        book.remote = remote_book
        book.path = remote_book.path
        book.title = remote_book.title
    end
    for _, row in ipairs(cached) do
        if type(row.file) == "string" and exists(row.file) then
            add_file(row.file)
            local local_book = local_by_file[row.file]
            local book = local_book and local_book.id == row.book_id and local_book
                or book_for(row.book_id, basename(row.file), row.file .. "\0cache")
            for _, record in ipairs(row.records or {}) do
                if type(record) == "table" and type(record.text) == "string" then
                    book.local_records[#book.local_records + 1] = {
                        record = record, file = row.file, book_id = row.book_id,
                    }
                end
            end
        end
    end
    for _, row in ipairs(remote) do
        local book = full_id(row.book_id) and by_id[row.book_id]
        if not book then
            local key, matched, ambiguous = title_key(row.title), nil, false
            for _, candidate in ipairs(books) do
                if candidate.remote and title_key(candidate.title) == key and matching_title(candidate.title, row.title) then
                    if matched then ambiguous = true; break end
                    matched = candidate
                end
            end
            -- 书名只能在身份未知且匹配唯一时兜底，不能合并已知的不同版本。
            if matched and not ambiguous and not full_id(matched.id) and not full_id(matched.cloud_id) then
                book = matched
            end
        end
        book = book or book_for(row.book_id, row.title)
        book.cloud_id = book.cloud_id or row.book_id
        if full_id(row.book_id) then by_id[row.book_id] = book end
        book.cloud_records[#book.cloud_records + 1] = row
    end
    table.sort(books, function(a, b) return title_key(a.title) < title_key(b.title) end)
    return books
end

local function candidate(server, item)
    if type(item) ~= "table" or type(item.text) ~= "string" then return end
    local name = item.text
    if name:find("/", 1, true) then return end
    local folder = (server.url or ""):gsub("^/+", ""):gsub("/+$", "")
    local path = folder .. "/" .. name
    if item.url ~= path and item.url ~= "/" .. path then return end
    local WebDAV = require("inkbridge_webdav")
    if not WebDAV._is_safe_remote_path(item.url) then return end
    local title, prefix = name:match("^(.*)%.(%x%x%x%x%x%x%x%x)%.InkBridge%.")
    prefix = prefix or name:match("^InkBridge%-(%x%x%x%x%x%x%x%x)%-")
    if not prefix or not WebDAV._is_inkbridge_record(name, prefix) then return end
    return prefix, title and (title:match("^(.*)%-%d%d%d%d%-%d%d%d%d%d%d%-") or title)
end

local function serverSnapshot(server)
    local copy = {}
    for key, value in pairs(server) do copy[key] = value end
    return copy
end

local function start(plugin, done, work, options)
    options = options or {}
    local epoch = Life.epoch
    if not Life.active(epoch) then done(false, "已停止扫描，结果不完整。", nil, nil, nil, true); return end
    local Network = require("ui/network/manager")
    local UI = require("ui/uimanager")
    local original_source = plugin.server
    if not original_source or original_source.type ~= "webdav" then done(false, "尚未配置 WebDAV 书库目录。") return end
    local source = serverSnapshot(original_source)
    local function source_unchanged()
        local current = plugin.server
        if type(current) ~= "table" then return false end
        for key, value in pairs(source) do
            if current[key] ~= value then return false end
        end
        for key in pairs(current) do
            if source[key] == nil then return false end
        end
        return true
    end
    if Library.busy or require("inkbridge_home_sync").running then done(false, "墨桥正在读取同步记录。") return end
    if not Network:isConnected() then done(false, "当前离线。") return end
    local client = Library.client(plugin, source)
    local active, timeout, pending, cancel = true
    client._target_valid = function() return active and Life.active(epoch) and source_unchanged() end
    local clock = os.time
    local socket_ok, socket = pcall(require, "socket")
    if socket_ok and type(socket.gettime) == "function" then clock = socket.gettime end
    local deadline = clock() + 90
    local function cleanup()
        active, Library.busy = false, nil
        Life.forget(cancel)
        UI:unschedule(timeout)
        if pending then UI:unschedule(pending); pending = nil end
    end
    local function finish(...)
        if not active then return end
        cleanup()
        if not Life.active(epoch) then done(false, "操作已中止，请刷新核对。", nil, nil, nil, true); return end
        done(...)
    end
    cancel = function() finish(false) end
    local function current()
        if not active or not Life.active(epoch) then return false end
        if clock() >= deadline then
            finish(false, "WebDAV 操作超时，请刷新核对。"); return false
        end
        if not source_unchanged() or (options.is_current and not options.is_current()) then
            finish(false, "WebDAV 目标已变化，请重新扫描。"); return false
        end
        if not Network:isConnected() then
            finish(false, "网络已断开，请重试。"); return false
        end
        return true
    end
    local function defer(fn)
        if not current() then return end
        pending = function()
            pending = nil
            if current() then
                local ok = xpcall(fn, function(message)
                    -- 只记录源码位置和调用栈，避免 provider 异常带出服务器凭据。
                    require("logger").warn("InkBridge library failure",
                        tostring(message):match("^[^\n]*:%d+:") or "unknown source", debug.traceback())
                    return message
                end)
                if not ok then finish(false, "WebDAV 操作失败，请重试。") end
            end
        end
        -- 扫描续批使用正延时，否则 nextTick 会在输入轮询前连续耗尽队列。
        if options.delay then UI:scheduleIn(options.delay, pending)
        else UI:nextTick(pending) end
    end
    timeout = function() finish(false, "WebDAV 操作超时，请刷新核对。") end
    Library.busy = true
    Life.watch(cancel)
    UI:scheduleIn(90, timeout)
    defer(function() work(client, finish, defer, current) end)
    return function(notify)
        if not active then return end
        if notify then finish(false, "已停止扫描，结果不完整。") else cleanup() end
    end
end

-- 缓存仅属于一次书库浏览，最多保留四个目录、合计 800 项。
function Library.cacheFolder(cache, path, books, folders)
    local total = #books + #folders
    for i = #cache, 1, -1 do
        local entry = cache[i]
        if entry.path == path then table.remove(cache, i)
        else total = total + #entry.books + #entry.folders end
    end
    if #books + #folders > 800 then return end
    while #cache >= 4 or total > 800 do
        local old = table.remove(cache, 1)
        total = total - #old.books - #old.folders
    end
    cache[#cache+1] = {path=path, books=books, folders=folders}
end

-- 文件夹浏览只列直接子项，不请求其他目录或逐条下载历史。
function Library.scanFolder(plugin, directory, done, options)
    return start(plugin, done, function(client, finish, defer, current)
        local WebDAV = require("inkbridge_webdav")
        local root = client.server.url or ""
        local base, path = normalize_path(root), normalize_path(directory or root)
        if not inside(path, base) or (path ~= base and not WebDAV._is_safe_remote_path(path)) then
            finish(false, "书库目录无效，请返回根目录。")
            return
        end
        local url = path == base and root or (root:sub(1,1) == "/" and "/" or "") .. path
        WebDAV.list_folder(client, url, function(ok, items)
            if not current() then return end
            if not ok or type(items) ~= "table" then finish(false, "无法读取 WebDAV 目录。") return end
            local books, folders, seen, index = {}, {}, {}, 1
            local function batch()
                if not current() then return end
                for i = index, math.min(index + 99, #items) do
                    local item = items[i]
                    local name, remote = item.text, item.url
                    if type(name) == "string" and type(remote) == "string" and name:sub(1,1) ~= "."
                            and WebDAV._is_safe_remote_path(remote) then
                        local key = normalize_path(remote)
                        if not seen[key] and key ~= path and inside(key, path)
                                and Library.parentFolder(key, base) == path then
                            seen[key] = true
                            if item.is_folder and visible_folder(name) then
                                folders[#folders+1] = {url=remote}
                            elseif item.is_file and book_file(name) then
                                books[#books+1] = {path=remote, title=name, item=item}
                            end
                        end
                    end
                end
                index = index + 100
                if index > #items then finish(true, {}, 0, books, folders); return end
                if options and options.progress then options.progress{books=#books, folders=#folders, skipped=0} end
                defer(batch)
            end
            batch()
        end, true)
    end, {delay=0.01, is_current=options and options.is_current})
end

function Library.scan(plugin, done, options)
    options = options or {}
    local wanted = options.book_id
    if wanted ~= nil and not full_id(wanted) then done(false, "书籍身份无效。"); return end
    return start(plugin, done, function(client, finish, defer, current)
        local WebDAV = require("inkbridge_webdav")
        local function listed_root(ok, items)
            if not current() then return end
            if not ok or type(items) ~= "table" then finish(false, "无法读取 WebDAV 书库目录。") return end
            local rows, seen, skipped, index = {}, {}, 0, 0
            local root_items = wanted and {} or items
            local remote_books, folders, walked = {}, {}, {}
            for _, item in ipairs(root_items) do
                if item.text:sub(1, 1) ~= "." and item.is_file and book_file(item.text) then
                    local rel = item.url
                    if WebDAV._is_safe_remote_path(rel) then
                        remote_books[#remote_books + 1] = { path = rel, title = item.text, item = item }
                    end
                elseif visible_folder(item.text) and item.is_folder and type(item.url) == "string"
                        and WebDAV._is_safe_remote_path(item.url) then
                    folders[#folders + 1] = { url = item.url, depth = 1 }
                end
            end
            local folder_index = 1
            local visited = 1
            local next_item
            local function walk_next()
                if not current() then return end
                if options.progress then
                    options.progress({books = #remote_books, folders = visited, skipped = skipped})
                    if not current() then return end
                end
                local folder = folders[folder_index]
                if not folder then
                    local sync_server = client.sync_server
                    if type(sync_server) ~= "table" or sync_server.type ~= "webdav"
                            or Library.same_target(sync_server, client.server) then
                        table.sort(items, function(a, b) return (tonumber(a.modification) or 0) > (tonumber(b.modification) or 0) end)
                        defer(next_item)
                    else
                        -- 书库和进度分属不同目录时，记录同样要绑定读取时的配置快照。
                        local sync_client = Library.client(client, serverSnapshot(sync_server))
                        WebDAV.list_folder(sync_client, sync_server.url or "", function(listed, history_items)
                            if not current() then return end
                            if not listed or type(history_items) ~= "table" then
                                skipped = skipped + 1
                                history_items = {}
                            end
                            items = history_items
                            client = sync_client
                            table.sort(items, function(a, b) return (tonumber(a.modification) or 0) > (tonumber(b.modification) or 0) end)
                            defer(next_item)
                        end)
                    end
                    return
                end
                folder_index = folder_index + 1
                if walked[folder.url] or folder.depth > 5 then return defer(walk_next) end
                walked[folder.url] = true
                WebDAV.list_folder(client, folder.url, function(listed, children)
                    if not current() then return end
                    visited = visited + 1
                    if not listed or type(children) ~= "table" then
                        skipped = skipped + 1
                        defer(walk_next)
                        return
                    end
                    for _, child in ipairs(children) do
                        if child.text:sub(1, 1) ~= "." and child.is_file and book_file(child.text) then
                            if WebDAV._is_safe_remote_path(child.url) then
                                remote_books[#remote_books + 1] = {
                                    path = child.url, title = child.text, item = child,
                                }
                            end
                        elseif visible_folder(child.text) and child.is_folder and type(child.url) == "string"
                                and WebDAV._is_safe_remote_path(child.url) then
                            folders[#folders + 1] = { url = child.url, depth = folder.depth + 1 }
                        end
                    end
                    defer(walk_next)
                end, true)
            end
            next_item = function()
                local item, prefix, title
                repeat
                    index = index + 1
                    item = items[index]
                    if not item then finish(true, rows, skipped, remote_books, folders) return end
                    if item.is_file then prefix, title = candidate(client.server, item)
                    else prefix, title = nil, nil end
                until prefix and (not wanted or prefix == wanted:sub(1, 8)) and not seen[item.url]
                seen[item.url] = true
                WebDAV.download(client, item.url, function(read, entry, _, etag)
                    if not current() then return end
                    if read and entry and full_id(entry.book_id) and entry.book_id:sub(1, 8) == prefix
                            and (not wanted or entry.book_id == wanted) then
                        local book_title = entry.book_name or title or ("书籍 · " .. prefix)
                        local ext = book_title:match("%.([^%.]+)$")
                        ext = ext and ext:lower()
                        if ext ~= "log" and ext ~= "json" and ext ~= "lua" and ext ~= "cfg" then
                            rows[#rows + 1] = {
                                item = item, server = client.server, book_id = entry.book_id, etag = etag,
                                title = book_title,
                                record = {
                                    source = type(entry.device_label) == "string" and entry.device_label or "墨桥",
                                    time = entry.updated_at, observed_at = item.modification,
                                    percent = entry.character_percent or entry.pos_percent or entry.percent,
                                    text = type(entry.text_anchor) == "string" and entry.text_anchor or "",
                                },
                            }
                        else skipped = skipped + 1 end
                    else skipped = skipped + 1 end
                    defer(next_item)
                end)
            end
            -- 单书查询只列同步目录，复用相同的路径、身份、强 ETag 记录结构。
            defer(wanted and next_item or walk_next)
        end
        if wanted then WebDAV.list_history(client, wanted:sub(1, 8), listed_root, true)
        else WebDAV.list_folder(client, client.server.url or "", listed_root, true) end
    end, options)
end

function Library.delete_cloud(plugin, book, row, done)
    local WebDAV = require("inkbridge_webdav")
    if not row or not full_id(row.book_id) or (book.id and book.id ~= row.book_id)
            or not Library.same_target(row.server, plugin and plugin.server)
            or candidate(plugin.server, row.item) ~= row.book_id:sub(1, 8) then
        done(false, "书籍或记录身份无法核对，未删除。") return
    end
    if not WebDAV.strong_etag(row.etag) then
        done(false, "服务器未提供可验证的记录版本，未删除。") return
    end
    -- 核验和条件删除始终使用用户确认时的同一路径、完整身份和版本。
    local path, id, version, file = row.item.url, row.book_id, row.etag, book.file
    local function same_book()
        if book.file ~= file or (book.id and book.id ~= id) then return false end
        if not file then return true end
        local Files = require("inkbridge_book_files")
        local ok, now = pcall(Files.snapshot, file)
        return ok and now and now.id == id and Files.matches(book, now)
    end
    start(plugin, done, function(client, finish, _, current)
        if not same_book() then
            finish(false, "本机书籍身份已变化，未删除。") return
        end
        -- start 已把扫描快照和生命周期绑定到后台轮询；派发前再次核对选中记录。
        WebDAV.download(client, path, function(ok, entry, _, etag)
            if not current() then return end
            if not ok or not entry or entry.book_id ~= id or etag ~= version
                    or not row.item or row.item.url ~= path or row.book_id ~= id or row.etag ~= version then
                finish(false, "云端记录已变化或无法核对，未删除。") return
            end
            if not same_book() then finish(false, "本机书籍身份已变化，未删除。") return end
            WebDAV.delete_file(client, path, function(deleted)
                finish(deleted, deleted and "已删除这条云端记录。" or "服务器未确认删除，请刷新核对。")
            end, version)
        end)
    end)
end

function Library.delete_local(row)
    return History.remove_record(row.file, row.book_id, row.record)
end

return Library
