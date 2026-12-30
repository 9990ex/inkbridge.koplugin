-- inkbridge_webdav.lua 负责两类工作：
-- 1. 调用 KOReader 自带的 WebDAV 目标选择器；
-- 2. 调用 KOReader Cloud Storage 的直接上传和只读下载接口。
--
-- 选择目录时插件保存所选服务器配置。需要条件头的写入使用宿主的网络库。

local UIManager = require("ui/uimanager")
local Life = require("inkbridge_lifecycle")
local Material = require("inkbridge_material")
local InfoMessage = Material.widget("infomessage")
local ConfirmBox = Material.widget("confirmbox")
local Event = require("ui/event")
local ButtonDialog = Material.widget("buttondialog")
local util = require("util")
local State = require("inkbridge_state")

local WebDAV = {}

-- 强格式 ETag 只能标识版本，不能证明服务器会拒绝过期的 DELETE。
-- 当前没有经过验证的目标；不要信任外部配置标志，也不在用户目录试删探测文件。
function WebDAV.can_auto_prune(server)
    return false
end

-- 某些 KOReader 插件方法可能是函数，也可能是带 __call 的 table。
-- 这个辅助函数同时兼容两种形式。
local function is_callable(value)
    if type(value) == "function" then return true end
    if type(value) ~= "table" then return false end
    local mt = getmetatable(value)
    return mt and mt.__call ~= nil
end

local function show(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 4 })
end

-- ── 内部错误码 → 用户看得懂的中文 ─────────────────────────────────────────
--
-- 这一层刻意与产生错误的地方分开：回调里返回的仍是稳定的英文错误码
-- （测试和排查都依赖它们），只有要显示给用户时才翻译成人话。
local ERROR_TEXT = {
    -- 记录读取/解码
    ["missing"]                     = "云端没有这条记录",
    ["empty"]                       = "记录内容为空",
    ["invalid_json"]                = "记录不是合法的 JSON",
    ["record_too_large"]            = "进度记录超过 64 KiB，已停止读取",
    ["read_failed"]                 = "读取进度文件失败",
    ["unsupported_schema"]          = "记录格式版本不受支持（可能是更新版本的插件写的）",
    ["missing_book_id"]             = "记录缺少书籍标识",
    ["invalid_book_name"]           = "记录里的书名格式不正确",
    ["invalid_percent"]             = "记录里的阅读百分比越界",
    ["invalid_xpointer"]            = "记录里的 xpointer 格式不正确",
    ["No open book"]                = "当前没有打开的书",
    ["No book is open"]             = "当前没有打开的书",
    ["book_changed"]                = "无法确认仍是打开时的书籍，请重新打开后再同步。",
    ["KOReader could not calculate the book content hash"] =
        "无法计算这本书的内容哈希（partialMD5）",
    -- 云存储
    ["WebDAV destination is not configured"] =
        "还没有设置 WebDAV 目标（菜单 → 设置 WebDAV 目标）",
    ["KOReader WebDAV provider is unavailable"] =
        "KOReader 的 WebDAV 组件不可用（请在插件管理里确认 Cloud storage 已启用）",
    ["local upload file is missing"] = "本地暂存文件不存在",
    ["invalid remote path"]          = "云端返回的文件名不合法，已拒绝",
    ["WebDAV list failed"]           = "读取云端目录失败（网络或认证问题）",
    ["WebDAV upload failed"]         = "上传失败",
    -- 跳转规划
    ["no_document"]                  = "当前没有打开的文档",
    ["no_record"]                    = "远端记录格式不正确",
    ["no_position"]                  = "记录里没有任何位置信息",
    ["no_page_count"]                = "无法获知本书的页数",
    ["moon_anchor_missing"]          = "没有可用于核对的静读天下正文片段",
    ["moon_anchor_search_failed"]    = "本机全文搜索未能完成",
    ["moon_anchor_not_found"]        = "正文片段在本书中未找到，为避免错跳已停止",
    ["moon_anchor_ambiguous"]        = "正文片段在本书中重复出现，无法唯一确认，为避免错跳已停止",
    ["moon_anchor_invalid"]          = "全文搜索没有返回可用的位置，为避免错跳已停止",
}

-- HTTP 状态码的常见含义，直接写给用户看，省得他们去查
local HTTP_HINT = {
    ["401"] = "（认证失败：请检查 WebDAV 用户名和密码）",
    ["403"] = "（服务器拒绝访问：请检查该目录的权限）",
    ["404"] = "（云端找不到该文件）",
    ["405"] = "（服务器不允许该操作）",
    ["409"] = "（路径冲突：请确认目标目录存在）",
    ["412"] = "（文件已被其他设备改动）",
    ["423"] = "（文件被锁定）",
    ["507"] = "（云端空间不足）",
}

--- 把内部错误码翻译成给用户看的中文。
--- 认不出的错误**原样返回**，不吞掉信息（宁可难看，也不要丢失排查线索）。
function WebDAV.describe_error(err)
    if err == nil then return "未知错误" end
    local text = tostring(err)

    if ERROR_TEXT[text] then return ERROR_TEXT[text] end

    -- 某些 provider 会把内层错误包一层：remote_record_invalid_json
    local inner = text:match("^remote_record_(.+)$")
    if inner then
        return "远端记录无法解析：" .. WebDAV.describe_error(inner)
    end

    -- 带 HTTP 状态码的形式：把码单独摘出来，并附上常见原因
    local code = text:match("HTTP%s+(%d%d%d)")
    if code then
        local action = text:find("download", 1, true) and "下载失败" or "上传失败"
        return action .. "（HTTP " .. code .. "）" .. (HTTP_HINT[code] or "")
    end

    return text
end

-- provider.base 承载服务器配置（地址、用户名、密码）。provider 可能往 base 上
-- 写字段（例如 Dropbox 的 run 会写 access_token），因此不能直接把插件保存的
-- 设置表挂上去——那样这些写入会回落到 settings.reader.lua。上游 KOReader 在
-- Cloud:uploadFile / Cloud:sync 里同样使用 util.tableDeepCopy(server) 传副本。
local function provider_base(server)
    if type(util.tableDeepCopy) == "function" then
        return util.tableDeepCopy(server)
    end
    local copy = {}
    for k, v in pairs(server or {}) do copy[k] = v end
    return copy
end

-- provider.run 可能把请求推迟到联网后。共享配置只在同步请求执行期间切换，
-- 并用单次门闩防止网络层重复调度导致重复上传、下载、列举或删除。
local function run_provider(provider, server, work, callback, show_unsupported, plugin, late_cleanup)
    local started, finished, dispatching = false, false, true
    local deferred_result, expire, cancel_wait
    local epoch = Life.epoch
    local function pack(...)
        return { n = select("#", ...), ... }
    end
    local function deliver(result)
        if finished then return end
        finished = true
        if cancel_wait then Life.forget(cancel_wait) end
        callback(unpack(result, 1, result.n))
    end
    local function perform()
        local old_base = provider.base
        local data = show_unsupported and G_reader_settings and G_reader_settings.data
        if type(data) ~= "table" then data = nil end
        local old_unsupported = data and data.show_unsupported
        local result = pack(pcall(function()
            provider.base = provider_base(server)
            if data then data.show_unsupported = true end
            return work()
        end))
        provider.base = old_base
        if data then data.show_unsupported = old_unsupported end

        -- 同步 provider 的业务回调放到 run 返回之后，避免 run 的保护 pcall
        -- 把调用方回调中的异常误判成 provider 调度异常并吞掉。
        if not result[1] then error(result[2]) end
        return unpack(result,2,result.n)
    end
    local function respond(...)
        local result = pack(...)
        if dispatching then deferred_result = result else deliver(result) end
    end
    local function request()
        if started or finished then return end
        started = true
        if cancel_wait then Life.forget(cancel_wait) end
        if expire then UIManager:unschedule(expire); expire=nil end
        if plugin and (not Life.active(epoch) or (plugin._target_valid and not plugin._target_valid())) then
            respond(false,"WebDAV 目标已变化。","not_started") return
        end
        local ready, background = pcall(function()
            if not plugin then return end
            local bg = require("inkbridge_background")
            if bg.supported(plugin) then return bg end
        end)
        if not ready then respond(false,"后台组件不可用。","not_started")
        elseif background then
            local safe = pcall(background.run,plugin,perform,respond,nil,15,late_cleanup)
            if not safe and not deferred_result then respond(false,"后台请求启动失败。","not_started") end
        else
            respond(pcall(perform))
        end
    end

    -- 整书和看板在自己的 Worker 中执行，使用各自的 valid。普通请求等待联网时也要能撤销。
    if plugin and not Life.active(epoch) then deliver(pack(false,"操作已取消。","not_started")); return end
    local dispatched, dispatch_err = pcall(provider.run, request)
    dispatching = false
    if deferred_result then
        deliver(deferred_result)
    elseif not dispatched and not started then
        deliver(pack(false, plugin and plugin._create_history and "调用云存储组件失败。" or tostring(dispatch_err),"not_started"))
    elseif not started and plugin and plugin._background_history and UIManager.scheduleIn then
        expire=function() if not started then deliver(pack(false,"等待联网超时。","not_started")) end end
        cancel_wait = function()
            if started or finished then return end
            UIManager:unschedule(expire)
            deliver(pack(false,"操作已取消。","not_started"))
        end
        Life.watch(cancel_wait)
        UIManager:scheduleIn(15,expire)
    end
end

-- 远端路径来自 WebDAV 服务器返回的文件名，不可信任，必须拒绝：
-- 反斜杠、控制字符（含 CR/LF/NUL/TAB）、".." 以及 "://"。
--
-- 为什么不用模式匹配（Lua pattern）：这里曾写成
--     remote_path:find("[\\\r\n\0]", 1)
-- 而这个模式是**非法的**——Lua 的模式扫描器在字符类里遇到 NUL 字节时会认为模式
-- 已经结束，于是抛出 “malformed pattern (missing ']')”。它位于 download() 的
-- 开头且无 pcall 保护，导致任何一次下载都会直接报错。
-- 教训：NUL 在模式里必须写 %z，且字符类里的 NUL 极难目测。这里改用逐字节检查，
-- 彻底不依赖模式转义语义，行为可被单元测试完全覆盖。
local function is_safe_remote_path(path)
    if type(path) ~= "string" or path == "" then return false end
    if path:find("..", 1, true) then return false end
    if path:find("://", 1, true) then return false end
    for i = 1, #path do
        local byte = path:byte(i)
        if byte < 32 or byte == 127 or byte == 92 then return false end
    end
    return true
end

-- 判断一个远端文件名是不是本书的 InkBridge 记录。
--
-- 这里必须特别小心 Lua 的模式语义：**Lua 模式没有“或”运算符**。
-- 旧实现写成
--     item.text:match("^.+" .. suffix .. "(txt|json)$")
-- 原意是“扩展名是 txt 或 json”，但 `|` 在 Lua 模式里只是普通字符，整个模式
-- 实际要求在文件名结尾出现字面量 "txt|json"，因此**永远无法命中**：
-- list_history 永远返回空列表，下载流程找不到任何历史记录。
-- 现在改为先取出扩展名逐个比较，再用字面量比较主干，彻底绕开模式语义。
local function is_inkbridge_record(name, prefix)
    if type(name) ~= "string" or type(prefix) ~= "string" or prefix == "" then
        return false
    end
    local stem, ext = name:match("^(.*)%.([%a%d]+)$")
    if not stem or (ext ~= "txt" and ext ~= "json") then return false end
    -- 新格式：<书名>-<时间>-<设备>.<短哈希>.InkBridge.txt
    local new_suffix = "." .. prefix .. ".InkBridge"
    if stem:sub(-#new_suffix) == new_suffix then return true end
    -- 旧格式（0.1.x）：InkBridge-<短哈希>-....txt
    -- 短哈希理论上来自 partialMD5（十六进制），但仍做转义以防出现模式元字符。
    local escaped = prefix:gsub("([^%w])", "%%%1")
    return stem:find("^InkBridge%-" .. escaped .. "%-", 1) ~= nil
end

-- 打开 KOReader 的 WebDAV 目标选择界面，并保存用户选中的 server table。
-- 只配了一台云服务器时,跳过"选服务器"那一步,直接进它的目录浏览。
--
-- 为什么值得做:只有一台服务器时,那个列表里只有一项 —— 点进去等于白点一次。
--
-- 依据:KOReader 自己的 CloudStorage:show() 就是这么跳过根列表的
-- (plugins/cloudstorage.koplugin/cloudstorage.lua:154-162,借 default_server)。
-- 这里**刻意不碰 default_server** —— 那是用户的设置,改了会影响他以后的行为。
--
-- "选目录"这一步省不掉:云浏览器里必须用户自己长按目录(cloudstorage.lua:241-245)。
--
-- 返回 true 表示已接管(进了目录浏览);false 表示调用方照旧走"列服务器"流程。
-- **任何一步不顺都返回 false** —— 这条捷径只该是优化,不该成为新的故障点。
--
-- ⚠️ 注意:这条捷径是照**老 API** 写的。现行 KOReader 把 **Cloud 插件**注册为
-- `ui.cloudstorage`,而 `openCloudServer` 在 CloudStorage 对象上 —— Cloud 插件没有它,
-- 所以下面那个 is_callable 判断**恒为 false**,这条捷径在现行版本上不会触发
-- (真正生效的是 Cloud:onShowCloudStorageList,见 pick_folder 的注释)。
-- 保留它是为了老版本;但**不要照抄它的内部实现**,那正是 pick_folder 第一次写错的原因。
function WebDAV.start_dir_pick_on_single_server(plugin, on_saved)
    local ok_all, handled = pcall(function()
        local ui = plugin and plugin.ui
        local manager = ui and ui.cloudstorage
        if not manager or not is_callable(manager.openCloudServer) then return false end

        -- 刷新 manager.servers(它平时只在云存储界面被打开时才加载)
        if is_callable(manager.loadSettings) then
            pcall(function() manager:loadSettings() end)
        end
        local servers = manager.servers
        if type(servers) ~= "table" or #servers ~= 1 then return false end
        local url = servers[1] and servers[1].url
        if type(url) ~= "string" then return false end

        manager.server_idx = 1
        -- 用 caller_choose_folder_callback 字段而不是 openCloudServer 的第 2 个参数:
        -- 它是在**异步回调里**才被读的(cloudstorage.lua:169),传参有可能在那个时序下丢失;
        -- 写字段则确定生效。
        manager.caller_choose_folder_callback = function(server)
            -- 用完立刻清掉:否则以后用户从文件管理器正常浏览云盘、长按目录时,
            -- 会再次触发我们这个回调,弹出一句莫名其妙的"墨桥…已保存"。
            manager.caller_choose_folder_callback = nil
            on_saved(server)
        end
        manager:openCloudServer(url, nil, true)
        return true
    end)
    if not ok_all then return false end
    return handled == true
end

-- 借 **KOReader 自己的云浏览器** 选一个目录,把选中的那一层回调出去。
--
-- 回调 on_folder(chosen):chosen = { name, type, address, username, password, url },
-- url 是**相对 address 的路径**(cloudstorage.lua:280-287 交出来的形状)。
-- 怎么把它变成"静读天下同步目录"的值,由调用方决定(见 Moonsync.dir_from_chosen)。
--
-- ★ 这里栽过一次,原因值得留档:**不能自己去开浏览器**。
--   `ui.cloudstorage` 在现行 KOReader 上是 **Cloud 插件**
--   (plugins/cloudstorage.koplugin/main.lua —— 它注册给 KOReader 的就是自己),
--   而 `openCloudServer` / `loadSettings` 是 **CloudStorage 对象**上的方法,
--   Cloud 插件**没有**这两个。上面那个 start_dir_pick_on_single_server 就是照
--   老 API 写的,在现行版本上 `is_callable(manager.openCloudServer)` 恒为 false,
--   也就是**一次都不会触发**;我照抄它的内部实现,结果同样恒为 false ——
--   表现就是"点进去又变成输入框",而没有任何报错。
--
--   通用入口只有一个:**Cloud:onShowCloudStorageList(cb)**。它自己 new 一个
--   CloudStorage、把 cb 装成 caller_choose_folder_callback、再 show()
--   (有 default_server 就直接进那台服务器的目录浏览,否则先列服务器)。
--   KOReader 自己的 exporter / statistics / vocabbuilder 插件也都是这么调它的。
--   列目录、排序、编码、服务器选择、断网提示全部归 KOReader。
--
-- 返回 true 表示已接管;false 表示云存储功能不可用,调用方应退回手动输入。
function WebDAV.pick_folder(plugin, on_folder)
    if type(on_folder) ~= "function" then return false end
    -- 老 API(ui.cloudstorage 就是 CloudStorage 的年代)才可能走这条捷径;
    -- 现行版本上它安静返回 false,由下面那个通用入口接管。
    if WebDAV.start_dir_pick_on_single_server(plugin, on_folder) then return true end

    local ui = plugin and plugin.ui
    local manager = ui and ui.cloudstorage
    if manager and is_callable(manager.onShowCloudStorageList) then
        manager:onShowCloudStorageList(on_folder)
        return true
    end
    return false
end

function WebDAV.pick_server(plugin)
    local function save(server)
        plugin.server = server
        G_reader_settings:saveSetting("inkbridge_webdav_server", server)
        show("墨桥：云同步目标已保存。")
    end

    -- 捷径:只配了一台服务器 → 直接进它的目录浏览
    if WebDAV.start_dir_pick_on_single_server(plugin, save) then return end

    local ui = plugin.ui
    if ui and ui.cloudstorage and is_callable(ui.cloudstorage.onShowCloudStorageList) then
        ui.cloudstorage:onShowCloudStorageList(save)
        return
    end
    local ok, SyncService = pcall(require, "apps/cloudstorage/syncservice")
    if not ok or not SyncService then
        -- 现行 KOReader 的云存储就是 plugins/cloudstorage.koplugin 自己，它会把自己
        -- 注册为 ui.cloudstorage（见其 main.lua 的 Cloud:init 与 PluginLoader 的
        -- registerModule）。更早的版本把云存储放在 frontend/apps/cloudstorage/，
        -- 那条路径和对应的 SyncService 组件都已不存在 —— 这里没有可用的兜底，
        -- 直接给出可执行的提示，而不是让用户对着“picker unavailable”猜。
        show("墨桥：找不到 KOReader 的云存储功能。请在「插件管理」里启用 Cloud storage 后重试。")
        return
    end
    local picker = SyncService:new{}
    picker.onConfirm = save
    UIManager:show(picker)
end

-- 直接上传一个已经准备好的历史记录文件。
--
-- 这里刻意使用 Cloud Storage 的 uploadFile，而不是 SyncService：
-- SyncService 会先 GET 同名远端文件，首次上传时 WebDAV 的 404 响应
-- 可能被保存为 .temp，随后被错误地当成 JSON 解析，导致真正的 PUT
-- 永远不会执行。Cloud Storage 的成功回调只在 provider 返回 2xx 后触发。
function WebDAV.upload(plugin, staged_path, callback)
    callback = callback or function() end
    local server = plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(false, "WebDAV destination is not configured")
        return
    end

    if type(staged_path) ~= "string" or staged_path == "" then
        callback(false, "local upload file is missing")
        return
    end
    local file = io.open(staged_path, "rb")
    if not file then
        callback(false, "local upload file is missing")
        return
    end
    file:close()

    local ui = plugin.ui
    local manager = ui and ui.cloudstorage
    local providers = manager and manager.providers
    -- KOReader releases before the Cloud Storage upload helper exposed
    -- `manager:uploadFile`, while still providing the WebDAV provider API.
    -- Use that API directly as a compatibility path.
    local provider = providers and providers[server.type]
    if not provider or type(provider.run) ~= "function"
            or type(provider.uploadFile) ~= "function" then
        callback(false, "KOReader WebDAV provider is unavailable")
        return
    end

    -- Cloud:uploadFile 通常只回调一次；这个保护也覆盖了异常 provider
    -- 或网络重试实现重复回调的情况，避免界面显示相互矛盾的结果。
    local finished = false
    local function finish(ok, err, status)
        if finished then return end
        finished = true
        callback(ok, err, status)
    end

    if plugin._create_history then
        -- 普通上传接口不能表达“仅新建”，不允许失败后退回无条件 PUT。
        local name = staged_path:match("([^/\\]+)$")
        local path = (server.url or ""):gsub("/+$", "") .. "/" .. (name or "")
        if not name or not name:match("%.%x+%.InkBridge%.txt$") or not is_safe_remote_path(path) then
            finish(false,"invalid remote path"); return
        end
        local input = io.open(staged_path,"rb")
        local body = input and input:read(65537)
        if input then input:close() end
        if not body or #body > 65536 then finish(false,body and "record_too_large" or "read_failed"); return end
        run_provider(provider,server,function()
            local url = server.address:gsub("/+$", "") .. "/" .. util.urlEncode(path:gsub("^/+", ""), "/")
            local code = require("inkbridge_moonsync").request(server,url,"PUT",body,{["If-None-Match"]="*"})
            return code
        end,function(safe,code,status)
            if safe and type(code)=="number" and code>=200 and code<300 then finish(true)
            elseif not safe and status=="not_started" then
                finish(false,"上传请求未发出："..code,status)
            elseif code==412 then finish(false,"云端已有同名记录，已保留原件。")
            elseif safe and type(code)=="number" then finish(false,"WebDAV upload failed: HTTP "..code)
            else finish(false,"上传结果未确认，请先核对云端记录。","unconfirmed") end
        end,false,plugin)
        return
    end

    if manager and type(manager.uploadFile) == "function" then
        local call_ok, call_err = pcall(function()
            manager:uploadFile(server, staged_path,
                function() finish(true) end,
                function() finish(false, "WebDAV upload failed") end)
        end)
        if not call_ok then finish(false, tostring(call_err)) end
        return
    end

    run_provider(provider, server, function()
        return provider.uploadFile(server.url, staged_path, nil)
    end, function(ok, code)
        if not ok then finish(false, tostring(code))
        elseif type(code) == "number" and code >= 200 and code < 300 then finish(true)
        else finish(false, "WebDAV upload failed: HTTP " .. tostring(code)) end
    end)
end

-- 只读下载远端记录。
--
-- 不能把“下载”也交给 SyncService.sync：KOReader 的这个接口虽然会先
-- 下载远端文件，但 merge 回调返回 true 后一定会再次 PUT local_path。
-- 因此下载动作使用已经加载的 WebDAV provider 直接 GET，保证不会修改
-- WebDAV 上的记录。
function WebDAV.download(plugin, remote_path, callback)
    local server = plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(false, nil, "WebDAV destination is not configured")
        return
    end

    local ui = plugin.ui
    local manager = ui and ui.cloudstorage
    local providers = manager and manager.providers
    local provider = providers and providers.webdav
    if not provider or type(provider.run) ~= "function"
            or type(provider.downloadFile) ~= "function" then
        callback(false, nil, "KOReader WebDAV provider is unavailable")
        return
    end

    if not is_safe_remote_path(remote_path) then
        callback(false, nil, "invalid remote path")
        return
    end
    -- 本地临时文件由插件决定（纯 ASCII 名，见 main.lua 的 _download_staging_path）
    local path = plugin:_download_staging_path()
    os.remove(path)
    run_provider(provider, server, function()
        local exceeded = false
        local success,code,etag = pcall(provider.downloadFile,remote_path,path,function(bytes)
            if bytes > 65536 then exceeded=true; error("record_too_large") end
        end)
        if not success then
            local loaded = package.loaded.socketutil
            if loaded and loaded.reset_timeout then loaded:reset_timeout() end
        end
        if exceeded then return false,nil,"record_too_large" end
        if not success then return false,nil,"read_failed" end
        if code == 404 then return true, nil, "missing" end
        if code ~= 200 then return false, nil, "WebDAV download failed: HTTP " .. tostring(code) end
        local remote, err = State.read_file(path)
        if not remote then return false, nil, "remote_record_" .. tostring(err) end
        return true, remote, nil, etag
    end, function(safe, ok, remote, err, etag, deferred)
        if not deferred then os.remove(path) end
        if not safe then callback(false, nil, tostring(ok)); return end
        callback(ok, remote, err, etag)
    end,false,plugin,function() os.remove(path) end)
end

-- 整书只读 GET，流式写入调用方独占的暂存目录；不经过会回传 PUT 的 sync。
-- 自行保留 http.request 的传输结果，避免旧 provider 丢弃首返回值后把半包当成成功。
function WebDAV.download_file(plugin, remote_path, path, callback, options)
    options = options or {}
    local server = plugin.server
    local providers = plugin.ui and plugin.ui.cloudstorage and plugin.ui.cloudstorage.providers
    local provider = providers and providers.webdav
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(false, "尚未设置 WebDAV 书库目录。") return
    end
    if not provider or type(provider.run) ~= "function" then
        callback(false, "KOReader 的 WebDAV 组件不可用。") return
    end
    if not is_safe_remote_path(remote_path) then callback(false, "云端文件路径无效。") return end
    -- GET 只借用联网调度，不在协程暂停期间占用共享 provider.base。
    if options.pause then
        local run = provider.run
        provider = { run = function(fn)
            local waiting = true
            run(function() if waiting then fn() end end)
            waiting = false
        end }
    end
    run_provider(provider, server, function()
        if options.valid and not options.valid() then return false, "下载已取消或目标已变化。" end
        local lfs = require("libs/libkoreader-lfs")
        if lfs.symlinkattributes(path) then return false, "暂存文件已存在，未覆盖。" end
        local file = io.open(path, "wb")
        if not file then return false, "无法创建下载暂存文件。" end
        local bytes, write_failed, size_exceeded = 0, false, false
        local expected = tonumber(options.size)
        local max_bytes = tonumber(options.max_bytes)
        local time = require("ui/time")
        local last_progress = time.now()
        local deadline = options.deadline or (time.now() + time.s(tonumber(options.timeout) or 300))
        local socketutil = require("socketutil")
        local safe, transferred, code, headers = pcall(function()
            local request = {
                url = server.address:gsub("/+$", "") .. "/" .. util.urlEncode(remote_path:gsub("^/+", ""), "/"),
                method = "GET", user = server.username, password = server.password, redirect = false,
                headers = { Host = require("inkbridge_ipv6").host(server.address) },
                sink = function(chunk, err)
                    if err then write_failed = true; return nil, err end
                    if chunk then
                        if time.now() >= deadline or (options.valid and not options.valid()) then
                            write_failed = true; return nil, socketutil.SINK_TIMEOUT_CODE
                        end
                        -- 书目声明的大小也是流式写盘上限，不能先写完整个异常响应才拒绝。
                        if (expected and bytes + #chunk > expected)
                                or (max_bytes and bytes + #chunk > max_bytes) then
                            size_exceeded = true; return nil, "download size exceeded"
                        end
                        if not file:write(chunk) then write_failed = true; return nil, "local write failed" end
                        bytes = bytes + #chunk
                        local now = time.now()
                        if options.progress and now - last_progress >= time.s(1) then
                            last_progress = now
                            options.progress(bytes, expected)
                        elseif options.flush_progress and now - last_progress >= time.s(1) then
                            last_progress = now
                            file:flush()
                        end
                    end
                    return 1
                end,
            }
            if options.pause then return require("inkbridge_android_get")(request,options.pause) end
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
            return require("socket.http").request(request)
        end)
        local reset = pcall(socketutil.reset_timeout, socketutil)
        local close_ok, closed = pcall(file.close, file)
        if size_exceeded then
            return false, max_bytes and not expected and "下载文件超过大小或可用空间上限。"
                or "下载文件超过书目大小，请刷新书目后重试。"
        end
        if not safe or not reset or not transferred or code ~= 200 or write_failed or not close_ok or not closed then
            return false, type(code) == "number" and ("下载失败（HTTP " .. code .. "），未保存书籍。")
                or "下载传输或文件写入失败，未保存书籍。"
        end
        local length = type(headers) == "table" and tonumber(headers["content-length"])
        if bytes == 0 or (length and length ~= bytes) or (expected and expected ~= bytes) then
            return false, "下载文件大小不符，请刷新书目后重试。"
        end
        if time.now() >= deadline or (options.valid and not options.valid()) then return false, "下载已取消、超时或目标已变化。" end
        return true, nil, type(headers) == "table" and headers.etag
    end, function(safe, ok, message, etag)
        if not safe then callback(false, "WebDAV 下载失败，请重试。")
        else callback(ok, message, etag) end
    end)
end

-- 列出当前书籍的历史记录。
-- 记录文件名以书名开头，但书名可能包含空格或中文；这里依赖 WebDAV
-- provider 的 listFolder，而不是自行拼接目录或做全盘搜索。
function WebDAV.list_history(plugin, prefix, callback, include_unsupported)
    local server = plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(false, nil, "WebDAV destination is not configured")
        return
    end
    local ui = plugin.ui
    local manager = ui and ui.cloudstorage
    local providers = manager and manager.providers
    local provider = providers and providers.webdav
    if not provider or type(provider.run) ~= "function"
            or type(provider.listFolder) ~= "function" then
        callback(false, nil, "KOReader WebDAV provider is unavailable")
        return
    end
    run_provider(provider, server, function()
        local result = provider.listFolder(server.url or "", true)
        -- KOReader 的 listFolder 在网络、认证或 HTTP 错误时可能返回 nil。
        -- nil 不能等同于空列表，否则会误报“没有历史记录”，掩盖真正的同步失败。
        if type(result) ~= "table" then
            return false, nil, "WebDAV list failed"
        end
        local entries = {}
        for _, item in ipairs(result) do
            -- 同时识别旧格式 InkBridge-<hash>-... 和新格式
            -- ...<hash>.InkBridge.txt，升级后不会丢失历史记录。
            if item.is_file and is_inkbridge_record(item.text, prefix) then
                table.insert(entries, item)
            end
        end
        table.sort(entries, function(a, b)
            local am = tonumber(a.modification) or 0
            local bm = tonumber(b.modification) or 0
            if am == bm then return a.text > b.text end
            return am > bm
        end)
        return true, entries
    end, function(safe, ok, entries, err)
        if not safe then callback(false, nil, tostring(ok)); return end
        callback(ok, entries, err)
    end,include_unsupported,plugin)
end

-- 删除云端的**某一个**文件(目前只有"清理过期历史记录"用)。
--
-- 为什么不用 CloudStorage 自带的删除:那个挂在文件管理器的长按菜单上,只能人手点,
-- 代码里调不到。provider.deleteFile(url) 可以直接调,但要像 list/upload 一样先把
-- provider.base 摆成目标服务器。
--
-- 两条自我约束:
--   * 远端路径来自服务器返回的列表项,**不可信任** —— 这里复用和下载同一套
--     is_safe_remote_path 校验。删错东西比读错东西严重得多;
--   * **不抛异常**。调用方都在"上传成功"之后,删不掉一条旧记录绝不能让人以为上传失败了。
--
-- 回调 (ok, err)。
function WebDAV.strong_etag(etag)
    return type(etag) == "string" and etag:sub(1, 1) == '"' and etag:sub(-1) == '"'
        and #etag >= 2 and not etag:sub(2, -2):find('[%c" ]')
end

-- KOReader 的 provider DELETE 不支持 If-Match；仅书库单条删除走条件请求。
local function delete_if_match(server, url, etag)
    local http = require("socket.http")
    local timeouts = require("socketutil")
    local path = server.address:gsub("/+$", "") .. "/" .. util.urlEncode(url, "/"):gsub("^/+", "")
    timeouts:set_timeout(timeouts.FILE_BLOCK_TIMEOUT, timeouts.FILE_TOTAL_TIMEOUT)
    local ok, code = pcall(function()
        local _, status = http.request{
            url = path, method = "DELETE", user = server.username, password = server.password,
            redirect = false, headers = { ["If-Match"] = etag, Host = require("inkbridge_ipv6").host(server.address) },
        }
        return tonumber(status)
    end)
    timeouts:reset_timeout()
    return ok and type(code) == "number" and code >= 200 and code < 300
end

function WebDAV.delete_file(plugin, url, callback, etag)
    if type(callback) ~= "function" then return end
    local server = plugin and plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(false, "WebDAV destination is not configured")
        return
    end
    if not is_safe_remote_path(url) then
        callback(false, "invalid remote path")
        return
    end
    if etag ~= nil and not WebDAV.strong_etag(etag) then
        callback(false, "invalid WebDAV ETag")
        return
    end

    local ui = plugin.ui
    local manager = ui and ui.cloudstorage
    local providers = manager and manager.providers
    local provider = providers and providers.webdav
    if not provider or type(provider.run) ~= "function"
            or (etag == nil and type(provider.deleteFile) ~= "function") then
        callback(false, "KOReader WebDAV provider cannot delete files")
        return
    end

    run_provider(provider, server, function()
        if etag ~= nil then return delete_if_match(server, url, etag) end
        return provider.deleteFile(url)
    end, function(ok, result)
        if not ok then callback(false, tostring(result))
        elseif result then callback(true, nil)
        else callback(false, "WebDAV delete failed") end
    end,false,plugin)
end

-- 列出一个**任意目录**(只读元数据,不下载内容),把文件项交给回调。
--
-- 为什么需要它:静读天下的 .po 不在当前 server.url 的历史记录里,要单独列它那个目录,
-- 才能拿到**服务器时间**(列表项自带的 modification,Unix 秒)—— 这正是 KO 记录
-- 时间戳的来源。之前去解析 HTTP 的 Last-Modified 响应头,真机上取不到,所以改走这条
-- 已经验证可用的路。列表只读元数据,**不消耗网盘的下载额度**。
--
-- folder_path 以 "/" 开头表示从服务器根算起,否则相对 server.url。
function WebDAV.list_folder(plugin, folder_path, callback, include_folders)
    local server = plugin and plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(false, nil, "WebDAV destination is not configured")
        return
    end
    local ui = plugin.ui
    local manager = ui and ui.cloudstorage
    local providers = manager and manager.providers
    local provider = providers and providers.webdav
    if not provider or type(provider.run) ~= "function"
            or type(provider.listFolder) ~= "function" then
        callback(false, nil, "KOReader WebDAV provider is unavailable")
        return
    end

    -- ★ 列目录期间**临时**让 provider 不要按扩展名过滤。
    --
    -- KOReader 的 WebDAV provider 在解析 PROPFIND 结果时是这么筛的:
    --     if show_unsupported or DocumentRegistry:hasProvider(item_name) then … end
    -- 而 `.po` **不在 KOReader 的文档类型表里**(那是静读天下自己的格式),
    -- 所以不打开 show_unsupported 时,`.po` 压根不会出现在列表里 ——
    -- 表现是「静读天下：无数据」「目录里没有 .po 文件」,而文件明明躺在那里。
    -- 真机上就是这个原因,用户只好去全局打开 show_unsupported。
    --
    -- 只改内存里的 show_unsupported，不调用会持久化的 toggleShowFilesMode；
    -- run_provider 仅在真正列目录的同步调用期间启用并按原值恢复。
    run_provider(provider, server, function()
        local result = provider.listFolder(folder_path or "", true)
        -- listFolder 在网络/认证/HTTP 出错时可能返回 nil，不能等同于空目录
        if type(result) ~= "table" then return false, nil, "WebDAV list failed" end
        local out = {}
        for _, item in ipairs(result) do
            if item.is_file or (include_folders and item.is_folder) then out[#out + 1] = item end
        end
        return true, out
    end, function(safe, ok, items, err)
        if not safe then callback(false, nil, tostring(ok)); return end
        callback(ok, items, err)
    end, true,plugin)
end

-- 章节与长选段只从本机核验过的位置读取，不跳页、不修改云端记录。
function WebDAV.history_preview(plugin, remote)
    local plan = WebDAV._plan_jump(plugin, remote)
    local chapter, excerpt
    local History = require("inkbridge_home_history")
    local anchor = History.anchorText(remote.text_anchor, remote.anchor_skip)
    if plan and plan.xpointer then
        chapter = History.captureChapter(plugin.ui, { xpointer = plan.xpointer })
        local doc = plugin.ui.document
        if type(doc.getTextFromXPointer) == "function" then
            local text = doc:getTextFromXPointer(plan.xpointer)
            if type(text) == "string" then
                local suffix = State._utf8_sub_range(text, State._xpointer_text_offset(plan.xpointer) + 1, 160)
                local normalized = suffix:gsub("%s", ""):gsub("\227\128\128", "")
                local expected = type(anchor) == "string" and anchor:gsub("%s", ""):gsub("\227\128\128", "")
                if expected and expected ~= "" and normalized:sub(1, #expected) == expected then
                    excerpt = State._utf8_sub(normalized, 100)
                end
            end
        end
    end
    return chapter or "无法核验章节", excerpt or anchor or "暂无正文摘要"
end

-- 最近三条墨桥记录与可选 Moon+ 记录使用无图标文字卡片，逐条只读补全。
function WebDAV.choose_history(plugin, entries, on_select, extra)
    local epoch = Life.epoch
    local items, sources = {}, {}
    local ui, active = plugin.ui, true
    local doc = ui and ui.document
    local book_id = doc and State.book_id(doc.file, ui)
    local opts, panel
    local function dismiss() active = false end
    local function select(callback)
        return function()
            dismiss(); UIManager:close(panel); callback()
        end
    end
    for i, item in ipairs(entries) do
        if i > 3 then break end
        items[#items + 1] = { meta = "墨桥 · 正在读取时间与设备…", chapter = "正在读取章节…",
            excerpt = "正在读取文段…", callback = select(function() on_select(item) end) }
        sources[#sources + 1] = item
    end
    local has_extra = type(extra) == "table" and type(extra.text) == "string"
    if has_extra then
        items[#items + 1] = { meta = extra.text, chapter = extra.preview_entry and "正在读取章节…" or "静读天下",
            excerpt = extra.preview_entry and "正在读取文段…" or "暂无可预览的进度，可点击选择进度文件。",
            callback = select(function() if extra.on_select then extra.on_select() end end) }
        sources[#sources + 1] = extra
    end
    if #items == 0 then
        show("墨桥：没有找到这本书的历史记录。")
        return
    end
    opts = {
        title = has_extra and "选择要跳转的进度"
                             or "选择远端历史记录（最近三次）",
        subtitle = "点击记录比较位置，再确认跳转", items = items, on_dismiss = dismiss,
        close_text = "取消", compact_footer = true,
    }
    panel = Material.recordList(opts)
    plugin._history_dialog = panel
    UIManager:show(panel)
    local function alive()
        return active and Life.active(epoch) and ui and ui.document == doc and plugin._history_dialog == panel
    end
    local function refresh()
        if not alive() then return end
        opts._refreshing = true
        UIManager:close(panel); UIManager:show(Material.recordList(opts))
        opts._refreshing = nil
    end
    local function load(index)
        if not alive() or not items[index] then return end
        local row, source = items[index], sources[index]
        local finished = false
        local function advance()
            refresh()
            Life.nextTick(UIManager, function() load(index + 1) end)
        end
        local function done(ok, remote, err)
            if finished or not alive() then return end
            finished = true
            if ok and type(remote) == "table" and (source == extra or (book_id and remote.book_id == book_id)) then
                if source ~= extra then
                    local timestamp = tonumber(remote.updated_at)
                    row.meta = (timestamp and os.date("%m-%d %H:%M", timestamp) or "时间未记录")
                        .. " · " .. tostring(remote.device_label or remote.device_id or "远端设备")
                end
                local function previewed(safe,chapter,excerpt)
                    if not alive() then return end
                    row.chapter = safe and chapter or "无法核验章节"
                    row.excerpt = safe and excerpt or remote.text_anchor or "暂无正文摘要"
                    advance()
                end
                local background = require("inkbridge_background")
                if background.supported(plugin) and (not remote.xpointer or remote.require_unique_text) then
                    background.run(plugin,function() return WebDAV.history_preview(plugin,remote) end,previewed,alive,25)
                else
                    previewed(pcall(WebDAV.history_preview,plugin,remote))
                end
                return
            elseif source ~= extra or source.preview_entry then
                row.chapter = "无法读取此记录"
                row.excerpt = ok and "记录不属于当前书籍或内容无效。" or WebDAV.describe_error(err)
                row.meta = source == extra and source.text or "墨桥 · 读取失败"
            end
            advance()
        end
        local safe, err = pcall(function()
            if source == extra and source.prepare_preview then
                source.prepare_preview(alive, function(reason, label)
                    if finished or not alive() then return end
                    if reason then done(false, nil, reason) return end
                    if label then row.meta = label end
                    local ok, remote = pcall(source.preview_entry)
                    done(ok, remote, not ok and remote or nil)
                end)
            elseif source == extra then
                done(true, source.preview_entry and source.preview_entry())
            else
                WebDAV.download(plugin, source.url, done)
            end
        end)
        if not safe then done(false, nil, tostring(err)) end
    end
    Life.nextTick(UIManager, function() load(1) end)
end

-- ── 「首行对齐」：用首行文字定位，并把落点差几行如实算出来 ────────────────
--
-- 用户要求（2026-10-08）：**不同设备上第一行内容要一样**。查证后的结论与依据：
--
--   * 分页模式在**绘制**上就是一整页一整页画的：
--     ReaderView:drawPageView -> CreDocument:drawCurrentViewByPage -> gotoPage(page)
--     （koreader-master/frontend/apps/reader/modules/readerview.lua:487、
--      frontend/document/credocument.lua:850）；只有滚动模式才走
--     drawCurrentViewByPos（按 y 定位，readerview.lua:496）。
--   * 所以分页模式下屏幕顶端永远只可能是「本机某一页的第一行」：
--     readerrolling.lua:1203 的 _gotoXPointer 在 page 模式一律
--     _gotoPage(getPageFromXPointer(xp))；KOReader 自己要把选区滚出当前页时
--     也必须先切滚动模式（readerhighlight.lua:1874-1886），分页模式下连上下拖动
--     都只对滚动模式生效（readerrolling.lua:582）。
--   * 结论：**定位再准也控制不了「那一行显示在屏幕第几行」**。用户选择保持翻页模式，
--     因此墨桥能做的是：落点取「包含远端那一行的那一页」（宁可重读，不可漏读），
--     并把「远端那一行在本页第几行」如实算出来告诉用户，不假装对齐。
--
-- 另外用首行文字做一次**交叉校验**：xpointer 在第三方分支上（如汉王 C7T）可能
-- 「解析成功却指到别处」（DocFragment 切分不同）。记录里的 text_anchor 就是远端
-- 屏幕第一行的正文，对不上就改用全文搜索 —— 那条路与 DOM 索引、spine 切分无关。

-- 某个 xpointer 处的「首行文字」，算法与 State.read_position 记录 text_anchor 时
-- 完全一致（同一段 DOM 文本 + 同一个字符偏移，与排版无关），这样才能拿来比对。
function WebDAV._anchor_of_xpointer(doc, xp)
    if type(doc) ~= "table" or type(xp) ~= "string" or xp == "" then return nil end
    if type(doc.getTextFromXPointer) ~= "function" then return nil end
    local ok, text = pcall(doc.getTextFromXPointer, doc, xp)
    if not ok or type(text) ~= "string" or text == "" then return nil end
    return State._make_anchor(text, State._xpointer_text_offset(xp))
end

-- xpointer 指的地方，和远端记录的首行文字是不是同一处。
--   * 记录里没有 text_anchor（旧记录）或本机取不到文字 -> 无从核对，不推翻它；
--   * 拿得到文字就必须**逐字相同**：长度只有 20 字，前缀相同不足以证明是同一处。
function WebDAV._xpointer_matches_anchor(doc, xp, anchor)
    if type(anchor) ~= "string" or anchor == "" then return true end
    local here = WebDAV._anchor_of_xpointer(doc, xp)
    if not here then return true end
    return here == anchor
end

-- 本机一行的像素高度。照抄 KOReader 自己算滚动步长用的式子
-- （readerrolling.lua:902 的 font_size × 1.1 × line_spacing%），避免两处口径不同。
-- 取不到字体设置时返回 nil（调用方就不报行号，而不是编一个数字）。
function WebDAV._line_height(doc)
    local configurable = type(doc) == "table" and doc.configurable or nil
    local font_size = tonumber(configurable and configurable.font_size)
    if not font_size then return nil end
    local spacing = tonumber(configurable.line_spacing) or 100
    local height = font_size * 1.1 * spacing / 100
    if height <= 0 then return nil end
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and type(Device) == "table" and Device.screen
            and type(Device.screen.scaleBySize) == "function" then
        local ok, scaled = pcall(Device.screen.scaleBySize, Device.screen, height)
        if ok and tonumber(scaled) then return tonumber(scaled) end
    end
    return height
end

local function rendered_line_number(doc, page, page_top, xp)
    if type(doc.getCurrentPage) ~= "function" or type(doc.gotoPage) ~= "function"
            or type(doc.getScreenPositionFromXPointer) ~= "function"
            or type(doc.getTextFromPositions) ~= "function" then
        return nil
    end

    local ok_page, current_page = pcall(doc.getCurrentPage, doc)
    current_page = ok_page and tonumber(current_page) or nil
    if not current_page then return nil end

    local moved = current_page ~= page
    local ok_lines, line_number = pcall(function()
        if moved then doc:gotoPage(page) end
        local top_y, top_x = doc:getScreenPositionFromXPointer(page_top)
        local here_y, here_x = doc:getScreenPositionFromXPointer(xp)
        if not tonumber(top_y) or not tonumber(top_x)
                or not tonumber(here_y) or not tonumber(here_x) then
            return nil
        end

        local range = doc:getTextFromPositions(
            { x = top_x, y = top_y }, { x = here_x, y = here_y }, true)
        local boxes = range and range.sboxes
        if type(boxes) ~= "table" or #boxes == 0 then return nil end

        local tolerance = (WebDAV._line_height(doc) or 0) * 0.35
        local line_count, line_center, line_samples, previous = 0, nil, 0, nil
        for _, box in ipairs(boxes) do
            local y = type(box) == "table" and tonumber(box.y) or nil
            local height = type(box) == "table" and tonumber(box.h) or nil
            if y then
                local center = y + (height or 0) / 2
                local same_line = line_center and math.abs(center - line_center) <= tolerance
                if not same_line and previous and height and height > 0
                        and previous.h and previous.h > 0 then
                    local overlap = math.min(y + height, previous.y + previous.h)
                        - math.max(y, previous.y)
                    same_line = overlap >= math.min(height, previous.h) * 0.5
                end
                if not same_line then
                    line_count = line_count + 1
                    line_center, line_samples = center, 1
                else
                    line_samples = line_samples + 1
                    line_center = line_center + (center - line_center) / line_samples
                end
                previous = { y = y, h = height }
            end
        end
        return line_count > 0 and line_count or nil
    end)

    if moved then
        local ok_restore = pcall(doc.gotoPage, doc, current_page)
        if not ok_restore then return nil end
        local ok_restored_page, restored_page = pcall(doc.getCurrentPage, doc)
        if not ok_restored_page or tonumber(restored_page) ~= current_page then return nil end
    end
    return ok_lines and line_number or nil
end

-- 算出跳过去之后，远端那一行落在本机这一页的第几行（页首是第 1 行）。
-- 返回 nil 表示算不出来（缺接口 / 缺字体设置），此时不编数字。
--
-- 返回：
--   page            落点页
--   page_top        该页页首的 xpointer
--   line_number     远端那一行在本页的行号（第 1 行 = 页首，即首行对齐）
--   first_line_same 首行是否与远端一致（nil = 无法判断）
function WebDAV._landing_info(doc, xp)
    local info = {}
    if type(doc) ~= "table" or type(xp) ~= "string" or xp == "" then return info end
    if type(doc.getPageFromXPointer) ~= "function" then return info end

    local ok_page, page = pcall(doc.getPageFromXPointer, doc, xp)
    page = ok_page and tonumber(page) or nil
    if not page or page < 1 then return info end
    info.page = page

    if type(doc.getPageXPointer) == "function" then
        local ok_top, top = pcall(doc.getPageXPointer, doc, page)
        if ok_top and type(top) == "string" and top ~= "" then
            info.page_top = top
        end
    end

    -- 优先读目标页实际排版的行框，避免字号公式与真实字体行高、段落间距不符。
    -- 只临时切换文档页、不派发阅读位置事件；计算后恢复原页。
    if info.page_top then
        local line_number = rendered_line_number(doc, page, info.page_top, xp)
        if line_number then
            info.line_number = line_number
            info.first_line_same = line_number == 1
            return info
        end
    end

    -- 较旧 KOReader 没有行框 API 时才用行高估算；有接口却取不到行框就不猜。
    local has_line_boxes = type(doc.getCurrentPage) == "function"
        and type(doc.gotoPage) == "function"
        and type(doc.getScreenPositionFromXPointer) == "function"
        and type(doc.getTextFromPositions) == "function"
    if not has_line_boxes and info.page_top and type(doc.getPosFromXPointer) == "function" then
        local ok_here, here_y = pcall(doc.getPosFromXPointer, doc, xp)
        local ok_top, top_y = pcall(doc.getPosFromXPointer, doc, info.page_top)
        local line_height = WebDAV._line_height(doc)
        if ok_here and ok_top and tonumber(here_y) and tonumber(top_y)
                and line_height and line_height > 0 then
            local delta = tonumber(here_y) - tonumber(top_y)
            if delta < 0 then delta = 0 end
            local line_number = math.floor(delta / line_height + 0.5) + 1
            info.line_number = line_number
            info.first_line_same = line_number == 1
            return info
        end
    end

    -- 算不出行号时退而求其次：直接比较两个 xpointer 是否同一点
    if info.page_top then
        if info.page_top == xp then
            info.line_number, info.first_line_same = 1, true
        elseif type(doc.compareXPointers) == "function" then
            local ok_cmp, cmp = pcall(doc.compareXPointers, doc, info.page_top, xp)
            if ok_cmp and tonumber(cmp) then
                info.first_line_same = tonumber(cmp) == 0
                if info.first_line_same then info.line_number = 1 end
            end
        end
    end
    return info
end

-- 把落点信息并进 plan（字段含义见 _landing_info）。
-- skip 为 true 时**不核算**：滚动模式下 GotoXPointer 走 _gotoPos，会把目标行放到
-- 视野顶部（readerrolling.lua:1207），首行天然对齐；按「落点页」去算反而会误报
-- 「首行对不齐」（滚动模式下没有「页」这回事）。
function WebDAV._with_landing(doc, plan, skip)
    if skip then return plan end
    local info = WebDAV._landing_info(doc, plan.xpointer)
    for key, value in pairs(info) do plan[key] = value end
    return plan
end

-- 规划一次跳转：按“可靠程度从高到低”挑选定位方式。
--
-- 为什么需要分级：页码只在本机排版下有意义（两台设备可能是 8922 页 vs 8689 页），
-- 而记录里的 percent 来自 ReaderFooter:getBookProgress()，本质是 pageno/pages，
-- 同样是“页序比例”，一样依赖排版。可用的锚点按可靠性排序：
--
--   1) xpointer 能在本机解析    -> 内容锚点，最精确
--   2) text_anchor + 全文搜索   -> 与 DOM 索引、spine 切分方式都无关，
--                                  能扛住 xpointer 失效（跨设备最常见的情况）
--   3) percent 页数换算          -> 最后的兜底（最不精确）
--   固定版式（PDF/CBZ）的页码由内容决定、与设备无关，直接用记录里的页码。
--
-- 重要：**无效 xpointer 绝不能直接交给 crengine**。gotoXPointer 的实现是
--   createXPointer(...) -> goToBookmark(xp) -> SetPos(xp.toPoint().y)
-- 解析失败时 xp 为 null、y 为 0，结果会直接跳到书首。所以第 1 步必须先做
-- isXPointerInDocument 校验（它等价于 !createXPointer().isNull()）。
-- 也不能拿 getPageFromXPointer 当判据：它在解析失败时静默返回 1。
--
-- 返回 plan 表，或 nil + 原因：
--   { method = "xpointer", xpointer = ... }
--   { method = "text",     xpointer = ..., hits = n, xpointer_mismatch = true? }
--   { method = "page",     page = n }        固定版式
--   { method = "percent",  page = n }        兜底
-- 前两种在**分页模式**下还会带上落点信息（滚动模式跳过核算，见 _with_landing）：
--   page / page_top / line_number / first_line_same
-- xpointer_mismatch 表示「远端 xpointer 在本机解析成功但指的别处，已改用首行文字」。
-- remote.require_unique_text：静读天下导入使用。必须全书唯一命中；不以章节映射或
--   百分比猜测重复命中的位置，无法确认时停止。
function WebDAV._plan_jump(plugin, remote, search)
    local ui = plugin and plugin.ui
    if not ui or not ui.document then return nil, "no_document" end
    if type(remote) ~= "table" then return nil, "no_record" end
    local doc = ui.document

    if doc.info and doc.info.has_pages then
        -- 固定版式：页码与设备无关
        local page = tonumber(remote.page)
        if page and page > 0 then return { method = "page", page = page } end
    elseif ui.rolling then
        -- 滚动模式下 GotoXPointer 把目标行放到视野顶部，首行天然对齐；
        -- 落点核算只对分页模式有意义（滚动模式连「页」都没有）。
        local scroll_mode = ui.view and ui.view.view_mode == "scroll"

        -- 1) xpointer：先校验可解析性，再用记录里的首行文字核对它有没有指对地方
        local xp = remote.xpointer
        local xpointer_mismatch = false
        if type(xp) == "string" and xp ~= ""
                and type(doc.isXPointerInDocument) == "function" then
            local ok, found = pcall(doc.isXPointerInDocument, doc, xp)
            if ok and found then
                if WebDAV._xpointer_matches_anchor(doc, xp, remote.text_anchor) then
                    return WebDAV._with_landing(doc,
                        { method = "xpointer", xpointer = xp }, scroll_mode)
                end
                -- 解析成功却与远端首行文字对不上：不能信它，改用文字搜索
                xpointer_mismatch = true
            end
        end

        -- 2) 文本锚点：全文搜索。普通同步记录可用内容高度比例消歧；
        --    静读天下导入则要求唯一命中，不允许章节或比例代替原文核对。
        local anchor = remote.text_anchor
        local search_ok, hits
        if type(anchor) == "string" and anchor ~= ""
                and type(doc.findAllText) == "function" then
            if search=="defer" then return nil,"defer" end
            if type(search)=="table" then
                search_ok,hits=true,search
            else
                -- 不支持子进程的宿主仍使用原生搜索，异常后必须恢复输入。
                local ok_dev, Device = pcall(require, "device")
                local can_ignore_input = ok_dev and Device and type(Device.setIgnoreInput) == "function"
                if can_ignore_input then pcall(Device.setIgnoreInput, Device, true) end
                search_ok, hits = pcall(doc.findAllText, doc, anchor, true, 0, 8, false)
                if can_ignore_input then pcall(Device.setIgnoreInput, Device, false) end
            end
        end

        if remote.require_unique_text then
            if type(anchor) ~= "string" or anchor == "" then
                return nil, "moon_anchor_missing"
            end
            if type(doc.findAllText) ~= "function" or not search_ok
                    or type(hits) ~= "table" then
                if type(doc.clearSelection) == "function" then
                    pcall(doc.clearSelection, doc)
                end
                return nil, "moon_anchor_search_failed"
            end
            if not search and type(doc.clearSelection) == "function" then
                pcall(doc.clearSelection, doc)
            end
            if #hits == 0 then return nil, "moon_anchor_not_found" end
            if #hits ~= 1 then return nil, "moon_anchor_ambiguous" end
            local hit = hits[1]
            if type(hit) ~= "table" or type(hit.start) ~= "string" or hit.start == "" then
                return nil, "moon_anchor_invalid"
            end
            -- 段尾为凑足六字而向前借的字只用于搜索。逐字走回真正的起点，
            -- 核对跨过的文字，不能通过拼接 DOM 路径假定两个位置在同一节点。
            local target, skip = hit.start, remote.anchor_skip
            if skip ~= nil then
                if type(skip) ~= "number" or skip < 1 or skip > 5 or skip ~= math.floor(skip)
                        or State._utf8_len(anchor) <= skip then return nil, "moon_anchor_invalid" end
                local ok, valid = pcall(function()
                    for _ = 1, skip do
                        local next_xp = doc:getNextVisibleChar(target)
                        if type(next_xp) ~= "string" or next_xp == "" or next_xp == target then return false end
                        target = next_xp
                    end
                    return doc:isXPointerInDocument(target)
                       and doc:getTextFromXPointers(hit.start, target, false) == State._utf8_sub(anchor, skip)
                end)
                if not ok or not valid then return nil, "moon_anchor_invalid" end
            end
            local plan = WebDAV._with_landing(doc,
                { method = "text", xpointer = target, hits = 1, unique_text = true },
                scroll_mode)
            if xpointer_mismatch then plan.xpointer_mismatch = true end
            return plan
        end

        if search_ok and type(hits) == "table" and #hits > 0 then
            local height = doc.info and tonumber(doc.info.doc_height) or nil
            local ratio = tonumber(remote.pos_percent)
            local expected
            if ratio and height and height > 0
                    and type(doc.getPosFromXPointer) == "function" then
                expected = math.max(0, math.min(1, ratio)) * height
            end
            local pick, pick_dist
            local function consider(hit)
                if not expected then pick = hit; return end
                local ok_pos, pos = pcall(doc.getPosFromXPointer, doc, hit.start)
                if ok_pos and tonumber(pos) then
                    local dist = math.abs(tonumber(pos) - expected)
                    if not pick_dist or dist < pick_dist then
                        pick, pick_dist = hit, dist
                    end
                elseif not pick then
                    pick = hit
                end
            end
            for i = 1, #hits do
                local hit = hits[i]
                if type(hit) == "table" and type(hit.start) == "string" then
                    if not expected then pick = hit; break end
                    consider(hit)
                end
            end
            -- findAllText 会顺带把命中高亮出来，用完清掉
            if not search and type(doc.clearSelection) == "function" then
                pcall(doc.clearSelection, doc)
            end
            if pick then
                local plan = WebDAV._with_landing(doc,
                    { method = "text", xpointer = pick.start, hits = #hits },
                    scroll_mode)
                if xpointer_mismatch then plan.xpointer_mismatch = true end
                return plan
            end
        end
    end

    -- 3) 页数比例兜底
    local percent = tonumber(remote.percent)
    if not percent then return nil, "no_position" end
    if type(doc.getPageCount) == "function" then
        local ok, total = pcall(doc.getPageCount, doc)
        total = ok and tonumber(total) or nil
        if total and total > 0 then
            return { method = "percent", page = math.max(1, math.floor(percent * total) + 1) }
        end
    end
    return nil, "no_page_count"
end

-- 远端位置较新时，询问用户是否跳转，并说明本机将用哪种方式定位
-- （把定位方式显示出来，是为了让“跳得准不准”这件事可诊断）。
-- 真正发出跳转事件。
-- 阅读器模块通过 ReaderUI:handleEvent 接收跳转事件；直接发给当前 ui
-- 比广播给所有窗口更可靠，尤其是在确认框关闭后的回调里。
function WebDAV._do_jump(ui, plan)
    if plan.method == "xpointer" or plan.method == "text" then
        ui:handleEvent(Event:new("GotoXPointer", plan.xpointer, plan.xpointer))
    elseif plan.method == "page" or plan.method == "percent" then
        ui:handleEvent(Event:new("GotoPage", plan.page))
    end
end

local function preview_anchor(entry)
    if not entry then return end
    return require("inkbridge_home_history").anchorText(entry.text_anchor, entry.anchor_skip)
end

local function preview_position(label, entry, remote)
    entry = entry or {}
    local lines = { label }
    local page, total = tonumber(entry.page), tonumber(entry.total_pages)
    if page and total and total > 0 then
        local content_percent = tonumber(entry.pos_percent)
        local detail = content_percent and string.format(" · 内容位置 %.2f%%", content_percent * 100)
            or (tonumber(entry.percent) and string.format(" · 页序进度 %.2f%%", tonumber(entry.percent) * 100) or "")
        lines[#lines + 1] = string.format("第 %d / %d 页%s", page, total, detail)
    elseif tonumber(entry.percent) then
        lines[#lines + 1] = string.format("进度 %.2f%%", tonumber(entry.percent) * 100)
    else
        lines[#lines + 1] = "位置未记录"
    end
    local chapter = entry.home_chapter or entry.chapter
    if type(chapter) == "string" and chapter ~= "" then lines[#lines + 1] = "章节：" .. chapter end
    local anchor = preview_anchor(entry)
    if type(anchor) == "string" and anchor ~= "" then
        -- 记录载荷只保留短锚点；预览里固定拆成两行，避免窄屏把正文压成一条细小的长行。
        local chars = State._utf8_len(anchor)
        local split = math.max(1, math.ceil(chars / 2))
        local first = State._utf8_sub(anchor, split)
        local second = anchor:sub(#first + 1)
        lines[#lines + 1] = "正文：“" .. first
        if second ~= "" then
            lines[#lines + 1] = "　　" .. second .. "”"
        else
            lines[#lines] = lines[#lines] .. "”"
        end
    end
    if remote then
        local source = entry.device_label
        if type(source) == "string" and source ~= "" then lines[1] = label .. "（" .. source .. "）" end
        local stamp = tonumber(entry.updated_at)
        if stamp then lines[#lines + 1] = "记录时间：" .. os.date("%m-%d %H:%M", stamp) end
    end
    return table.concat(lines, "\n")
end

function WebDAV.sync_preview_text(local_entry, remote, plan)
    local local_anchor, remote_anchor = preview_anchor(local_entry), preview_anchor(remote)
    local comparison = "正文片段不足，无法比较"
    if type(local_anchor) == "string" and local_anchor ~= ""
        and type(remote_anchor) == "string" and remote_anchor ~= "" then
        comparison = local_anchor == remote_anchor and "正文片段一致" or "正文片段不同"
    end
    local lines = { preview_position("本机位置", local_entry, false), "",
        preview_position("远端位置", remote, true), "", "比较：" .. comparison }
    if plan then
        local methods = {
            xpointer = "内容锚点",
            text = "正文搜索",
            page = "固定版式页码",
            percent = "页数比例（近似）",
        }
        lines[#lines + 1] = "跳转预估：" .. (methods[plan.method] or "无法定位")
        if plan.first_line_same == false then
            lines[#lines + 1] = plan.line_number
                and string.format("首行可能不同：远端正文落在本页第 %d 行", plan.line_number)
                or "首行可能不同：本机排版与远端不同"
        end
    end
    return table.concat(lines, "\n")
end

local function show_jump_feedback(plan)
    if plan.first_line_same == false then
        if plan.line_number then
            show(string.format("墨桥：已跳转（本机排版不同，远端那一行在本页第 %d 行）。",
                plan.line_number))
        else
            show("墨桥：已跳转（本机排版不同，首行对不齐）。")
        end
    else
        show("墨桥：已跳转到云端位置。")
    end
end

-- 静读天下按自己的断行重存，哪怕只早几字也可能退到上一页。沿用确认框，
-- 不根据一个固定字数猜用户是否真的回读。只有同一文本节点能直接相减。
local function previous_page_note(ui, plan)
    if not plan.page or not ui.view or ui.view.view_mode ~= "page" then return end
    local doc = ui.document
    local ok, previous = pcall(function()
        return doc:getVisiblePageCount() == 1 and doc:getCurrentPage() == plan.page + 1
    end)
    if not ok or not previous then return end
    local note = "静读天下：上一页"
    if plan.line_number then note = note .. string.format("第 %d 行", plan.line_number) end
    local got, top = pcall(doc.getPageXPointer, doc, plan.page + 1)
    local node = "^(.+/text%(%))%.%d+$"
    local path = got and type(top) == "string" and top:match(node)
    if path and plan.xpointer:match(node) == path then
        local distance = State._xpointer_text_offset(top) - State._xpointer_text_offset(plan.xpointer)
        if distance > 0 then note = note .. string.format("，距本页开头 %d 字", distance) end
    end
    return note .. "。"
end

function WebDAV.confirm_jump(plugin, remote, opts, search_hits)
    local ui = plugin.ui
    if not ui or not ui.document then return end
    local document, file = ui.document, ui.document.file
    -- 弹框不是执行边界：关闭/切书后的迟到按钮回调也必须拒绝。
    local function current_book()
        if plugin.ui ~= ui or ui.document ~= document or document.file ~= file then
            show("墨桥：当前书籍已关闭或变化，已取消旧的位置操作。")
            return false
        end
        if type(remote) == "table" and remote.book_id ~= nil then
            local ok_id, current_id = pcall(State.book_id, file, ui)
            local valid_remote_id = type(remote.book_id) == "string" and #remote.book_id == 32
                and not remote.book_id:find("[^%x]")
            local valid_current_id = type(current_id) == "string" and #current_id == 32
                and not current_id:find("[^%x]")
            if type(file) ~= "string" or not ok_id or not valid_remote_id
                    or not valid_current_id or current_id ~= remote.book_id then
                show("墨桥：当前打开的书籍与远端记录身份不一致，已停止跳转。")
                return false
            end
        end
        return true
    end
    if not current_book() then return end

    -- 缓存的是「读取到的远端位置」，不是声称已经采用；取消也可留作接缝比对。
    if not search_hits and not (opts and opts.home_replay) then
        require("inkbridge_home_history").observe(plugin, remote,
            remote.device_label == "静读天下" and "静读天下" or ("墨桥 · " .. tostring(remote.device_label or "远端")),
            file, remote.book_id) -- 已由 current_book 核对，入库沿用同一快照。
    end

    local background=require("inkbridge_background")
    local search=search_hits or (background.supported(plugin) and "defer" or nil)
    local plan, reason = WebDAV._plan_jump(plugin, remote,search)
    if reason=="defer" then
        local epoch = Life.epoch
        local xp = document.getXPointer and document:getXPointer()
        local function valid()
            return Life.active(epoch) and plugin.ui==ui and ui.document==document and document.file==file
                and not plugin._close_upload_started and (not plugin._target_valid or plugin._target_valid())
        end
        background.run(plugin,function()
            local hits=document:findAllText(remote.text_anchor,true,0,8,false)
            if type(hits)~="table" then return nil end
            local starts={}
            for i,hit in ipairs(hits) do starts[i]={start=hit.start} end
            return starts
        end,function(ok,hits)
            if not valid() then return end
            if xp and document:getXPointer()~=xp then show("墨桥：阅读位置已变化，已取消跳转。") return end
            if not ok or type(hits)~="table" then show("墨桥：正文搜索未完成，已保留原位置。") return end
            WebDAV.confirm_jump(plugin,remote,opts,hits)
        end,valid,25)
        return
    end
    if search_hits and plan and plan.xpointer then
        local checked,found=pcall(document.isXPointerInDocument,document,plan.xpointer)
        if not checked or not found then show("墨桥：正文位置未通过核验，已取消跳转。") return end
    end
    if not plan then
        -- already_confirmed 时调用方只想要"跳过去",失败也必须说出来
        if opts and opts.already_confirmed then
            show("墨桥：无法在本机文档上还原云端位置 —— " .. WebDAV.describe_error(reason))
        else
            show("墨桥：无法在本机文档上还原远端位置 —— " .. WebDAV.describe_error(reason))
        end
        return
    end

    -- 调用方已经问过用户了(例如"打开书时自动核对"):直接跳,不再问第二遍。
    if opts and opts.already_confirmed then
        if not current_book() then return end
        WebDAV._do_jump(ui, plan)
        if opts.on_applied then opts.on_applied() end
        -- 分页模式下首行对不齐是这个模式的固有粒度(见上面「首行对齐」一节),
        -- 但**不能静默**:知道对不齐就一定要说;行号算不出来时也照样说一句。
        show_jump_feedback(plan)
        return true
    end

    if opts and type(opts.on_upload) == "function" and type(opts.local_entry) == "table" then
        local display_remote = {}
        for key, value in pairs(remote) do display_remote[key] = value end
        if not display_remote.home_chapter and plan.xpointer then
            display_remote.home_chapter = require("inkbridge_home_history").captureChapter(ui,
                { xpointer = plan.xpointer })
        end
        local dialog
        dialog = ButtonDialog:new{
            title = "同步前位置对比",
            subtitle = WebDAV.sync_preview_text(opts.local_entry, display_remote, plan),
            subtitle_height = 460, subtitle_font_size = 17, subtitle_emphasis = true,
            title_size = 24, title_height = 58, content_gap = 16, footer_gap = 16,
            card_padding = 24, tonal = true,
            columns = 2, close_text = "取消",
            buttons = {
                {{ text = "跳转到远端", icon = "move.down", callback = function()
                    UIManager:close(dialog)
                    if not current_book() then return end
                    WebDAV._do_jump(ui, plan)
                    show_jump_feedback(plan)
                end }},
                {{ text = "上传本机", icon = "move.up", callback = function()
                    UIManager:close(dialog)
                    if not current_book() then return end
                    opts.on_upload()
                end }},
                {{ text = "取消", callback = function() UIManager:close(dialog) end }},
            },
        }
        UIManager:show(dialog)
        return
    end

    -- 确认框遵守一条规矩:**只在"需要你知道"的时候才多一行**。
    -- 原先它把"本机定位方式""命中几处"这类内部细节无条件摊开,五行起步,像调试输出
    -- (实测用户反馈"内容太冗余")。现在:
    --   * 进度、是否内容比例、方向提示 —— 并进第一行的括号里;
    --   * 定位方式**只在不是精确方式时**才显示(降级才是"跳得准不准"的关键);
    --   * 命中数**只在多命中**时才显示(那才有歧义)。
    local shown_pct = tonumber(remote.percent)
    local notes = {}
    if not shown_pct then
        -- 静读天下那条路进来的是 pos_percent(内容比例,≈62%),没有 percent(页数比例)。
        -- 以前这里只读 percent,于是永远显示「0.00%」—— 实测踩到。
        shown_pct = tonumber(remote.character_percent) or tonumber(remote.pos_percent)
        table.insert(notes, remote.character_percent and "正文字符比例" or "内容比例")
    end
    if type(remote.dir_note) == "string" and remote.dir_note ~= "" then
        table.insert(notes, remote.dir_note)
    end

    local lines = {
        string.format("远端阅读位置：%.2f%%%s", (shown_pct or 0) * 100,
                      #notes > 0 and ("（" .. table.concat(notes, "；") .. "）") or ""),
    }
    if remote.page and remote.total_pages then
        table.insert(lines, string.format("远端设备：第 %s / %s 页",
            tostring(remote.page), tostring(remote.total_pages)))
    end

    local method_label = {
        xpointer = "xpointer 内容锚点（精确）",
        text     = "文本锚点搜索（精确）",
        page     = "页码（固定版式）",
        percent  = "页数比例换算（近似）",
    }
    if plan.method ~= "xpointer" and plan.method ~= "text" then
        table.insert(lines, "本机定位方式：" .. (method_label[plan.method] or tostring(plan.method)))
        if type(remote.xpointer) == "string" and remote.xpointer ~= "" then
            table.insert(lines, "（远端 xpointer 在本机无法解析，已降级）")
        end
    elseif plan.method == "text" then
        if plan.xpointer_mismatch then
            -- 这条信息很值钱：说明远端 xpointer 在本机「解析成功但指错了地方」
            -- （第三方分支的 DocFragment 切分不同就会这样），所以改用首行文字定位。
            table.insert(lines, "本机定位方式：首行文字搜索（远端 xpointer 在本机指到别处，已忽略）")
        elseif plan.hits and plan.hits > 1 then
            table.insert(lines, string.format("（锚点命中 %d 处，取最接近的）", plan.hits))
        end
    end

    -- 首行能不能对齐，是用户最关心的一件事，所以如实写出来。
    -- 分页模式的固有粒度做不到一致（见「首行对齐」一节），这里不掩饰；
    -- 对齐时**不加行** —— 没消息就是好消息。
    local previous = remote.require_unique_text and remote.device_label == "静读天下"
        and previous_page_note(ui, plan)
    if previous then
        table.insert(lines, previous)
    elseif plan.first_line_same == false then
        if plan.line_number then
            table.insert(lines, string.format(
                "首行对不齐：远端那一行在本页第 %d 行（本机排版与远端不同）", plan.line_number))
        else
            table.insert(lines, "首行对不齐：远端那一行在本页靠下的位置（本机排版与远端不同）")
        end
    end
    table.insert(lines, "跳转过去吗？")

    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n"),
        ok_text = previous and "回到上一页" or "跳转",
        cancel_text = "留在原处",
        ok_callback = function()
            if not current_book() then return end
            WebDAV._do_jump(ui, plan)
        end,
    })
end

-- ── 「远端有没有比我新」的判定(纯函数,便于测试)─────────────────────────
--
-- 为什么用"服务器时间"而不是记录里的时间戳:
--   * KOReader 记录里的 updated_at 是**设备本地时钟**,两台机器差几分钟很正常;
--   * 而列表项自带的 modification 来自服务器(PROPFIND 的 getlastmodified,
--     provider 已经用 datetime.stringRFC1123ToSeconds 转成 Unix 秒),
--     静读天下 .po 的 Last-Modified 响应头也是**同一台服务器**给的 ——
--     两者单位一致、基准一致,可以直接比较。

-- 从候选里挑出"比本机上次看到的更新"的那些,按时间从新到旧。
--
--   candidates = { { source = "kpw6", time = 1699999999, ... }, ... }
--   seen       = { ["kpw6"] = 1699900000, ... }   -- 本机上次同步后记下的时间
--
-- **没有 seen 的候选一律跳过**:本机从没同步过这本书时不打扰用户
-- (第一次同步请用菜单里的「下载阅读进度」)。
function WebDAV.select_updates(candidates, seen)
    local out = {}
    for _, c in ipairs(candidates or {}) do
        local key = tostring(c and c.source or "")
        local t   = tonumber(c and c.time)
        local prev = tonumber(seen and seen[key])
        local previous_url=seen and seen["url:"..key]
        if key ~= "" and t and prev and (t > prev or (t==prev and c.id and previous_url and c.url~=previous_url)) then
            out[#out + 1] = c
        end
    end
    table.sort(out, function(a, b) return (tonumber(a.time) or 0) > (tonumber(b.time) or 0) end)
    return out
end

-- Unix 秒差 → 人话("刚刚" / "3 分钟前" / "2 小时前" / "3 天前")。
function WebDAV.human_age(seconds)
    local s = tonumber(seconds)
    if not s or s < 0 then return "未知" end
    if s < 60 then return "刚刚" end
    local m = math.floor(s / 60)
    if m < 60 then return tostring(m) .. " 分钟前" end
    local h = math.floor(m / 60)
    if h < 24 then return tostring(h) .. " 小时前" end
    return tostring(math.floor(h / 24)) .. " 天前"
end

-- KOReader provider 把 WebDAV 的 GMT 时间按本地时间解析；转换回真实 Unix 秒，
-- 供面向用户的相对时间显示使用。同步新旧判断仍保留 provider 原始值。
function WebDAV.correct_provider_time(seconds, offset)
    local value = tonumber(seconds)
    if not value then return nil end
    local correction = tonumber(offset)
    if correction == nil then
        correction = os.difftime(os.time(), os.time(os.date("!*t")))
    end
    return value + correction
end

-- 导出为测试钩子（下划线前缀表示非稳定接口，与 Syncery 的写法一致）。
WebDAV._is_safe_remote_path  = is_safe_remote_path
WebDAV._is_inkbridge_record  = is_inkbridge_record

return WebDAV
