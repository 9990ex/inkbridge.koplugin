-- 仅在手动打开设置或已明确启用时加载，不限制设备型号。屏保、手势锁和电源仍由宿主管理。
local Device = require("device")
local UI = require("ui/uimanager")
local PNG = require("inkbridge_dashboard_png")
local lfs = require("libs/libkoreader-lfs")
local dir = require("datastorage"):getSettingsDir() .. "/inkbridge/dashboard"
local file, stage = dir .. "/current.png", dir .. "/next.part"
local key = "inkbridge_dashboard"
local Board = {}
local hook, session, job, owner

local function config()
    local value = G_reader_settings:readSetting(key)
    return type(value) == "table" and value or {}
end

local function save(value) G_reader_settings:saveSetting(key, value) end
local function show(text)
    UI:show(require("inkbridge_material").widget("infomessage"):new{ text = text, timeout = 4 })
end

local function supported()
    return type(Device.supportsScreensaver) == "function" and Device:supportsScreensaver()
end

local function server()
    local value = owner and owner.server
    return type(value) == "table" and value.type == "webdav" and value.address
        and value.url ~= nil and value or nil
end

local function path(c)
    return c.path or "dashboard/portrait.png"
end

local function targetKey(c, s)
    return table.concat({ s.address or "", s.username or "", s.url or "", path(c) }, "\31")
end

local function remotePath(c, s)
    local base = (s.url or ""):gsub("^/+", ""):gsub("/+$", "")
    local relative = path(c):gsub("^/+", "")
    return base == "" and relative or base .. "/" .. relative
end

local function resetTarget(c, s)
    local target = s and targetKey(c, s)
    if c.target == target then return c end
    os.remove(file)
    os.remove(stage)
    c.target, c.downloaded = target, nil
    save(c)
    return c
end

local function canWake()
    local mgr, power = Device.wakeup_mgr, Device.powerd
    -- 当前后台刷新使用 LIPC 电源状态；不能把其他平台的同名闹钟接口视为兼容。
    return supported() and mgr and mgr.addTask and mgr.removeTasks and power and power.lipc_handle
        and power.getPowerdState and power.getCapacityHW
        and not G_reader_settings:isTrue("screensaver_rotate_auto_for_best_fit")
end

local function ready(c)
    local s = server()
    return s and c.enabled == true and type(c.downloaded) == "number" and PNG.validPath(path(c))
        and c.target == targetKey(c, s) and PNG.cached(file)
end

-- 旧内核没有 MemAvailable，沿用书库的空闲页 + 非活动文件页估计。未知时跳过后台任务。
local function enoughMemory()
    local f = io.open("/proc/meminfo", "r")
    if not f then return false end
    local text = f:read(1024) or ""
    f:close()
    local free = tonumber(text:match("MemFree:%s*(%d+)"))
    local available = tonumber(text:match("MemAvailable:%s*(%d+)"))
    local inactive = tonumber(text:match("Inactive%(file%):%s*(%d+)"))
    available = available or (free and inactive and free + inactive)
    return free and free >= 28 * 1024 and available and available >= 45 * 1024
end

local function matches(s)
    if session ~= s or not hook or not Device.screen_saver_mode then return false end
    local c, screen = config(), hook.screen
    return c.enabled == true and c.hourly == true and path(c) == s.path and canWake()
        and Device.wakeup_mgr == s.manager and screen.screensaver_widget == s.widget
        and screen.screensaver_lock_widget == s.lock and screen.image_file == file
        and s.widget.widget == s.image and s.image.file == file and s.image.file_do_cache == false
end

local function asleep(s)
    if not matches(s) then return false end
    local state = Device.powerd:getPowerdState()
    return state == "screenSaver" or state == "suspended"
end

local function cancelJob()
    if not job or job.cancelled then return end
    job.cancelled = true
    if job.stop then pcall(job.stop) end
end

function Board.resume()
    local s = session
    session = nil
    if s and s.wake then
        local mgr = s.manager
        local queue = mgr._task_queue
        local only = queue and #queue == 1 and queue[1].callback == s.wake and queue[1].epoch
        local ok, removed = pcall(mgr.removeTasks, mgr, nil, s.wake)
        -- v2026.07.1 删除末项不会清空 MockRTC。仅撤销仍与该项完全相符的记录。
        if ok and removed and only and #queue == 0 and mgr.rtc == package.loaded["device/kindle/mockrtc"]
                and mgr.rtc and mgr.rtc:getWakeupAlarmEpoch() == only then
            pcall(mgr.unsetWakeupAlarm, mgr)
        end
    end
    if s and s.pending then pcall(UI.unschedule, UI, s.pending) end
    cancelJob()
end

function Board.stop()
    Board.resume()
    if hook and hook.screen.setup == hook.wrapper then hook.screen.setup = hook.original end
    hook = nil
    owner = nil
end

-- 只为普通休眠准备文件图片，避免先解码原封面。关机、重启及缓存缺失走原方法。
function Board.install(plugin)
    owner = plugin or owner
    if hook then return true end
    local c = resetTarget(config(), server())
    if not supported() or not ready(c) then return false end
    local screen = require("ui/screensaver")
    if type(screen.setup) ~= "function" then return false end
    local original = screen.setup
    local function prepare(self)
        if not supported() or not ready(config()) then return false end
        local ui = require("apps/reader/readerui").instance or require("apps/filemanager/filemanager").instance
        if not ui then return false end
        self.ui, self.prefix, self.screensaver_type = ui, "", "random_image"
        self.show_message, self.overlay_message, self.event_message = false, nil, nil
        self.screensaver_background, self.image, self.image_file = "white", nil, file
        return true
    end
    local function wrapper(self, event, ...)
        if event == nil and hook and hook.wrapper == wrapper and self == screen then
            local ok, used = pcall(prepare, self)
            if ok and used then return end
        end
        return original(self, event, ...)
    end
    hook = { screen = screen, original = original, wrapper = wrapper }
    screen.setup = wrapper
    return true
end

-- 同时只允许一个写入者。取消后要等进程回收，避免迟到的写入覆盖下一个请求。
local function download(s)
    local worker = require("inkbridge_download_worker")
    if worker.collect and not worker.collect() then return false,"上次进程尚未退出，请稍后重试。" end
    local c = config()
    local webdav = server()
    if job then return false, "已有看板任务，请稍后再试。" end
    if not webdav or not PNG.validPath(path(c)) then return false, "请先设置 WebDAV 和 PNG 相对路径。" end
    c = resetTarget(c, webdav)
    if not enoughMemory() then return false, "可用内存不足，已跳过看板下载。" end
    if not require("ui/network/manager"):isConnected() then return false, "当前离线，请先连接 Wi-Fi。" end
    require("util").makePath(dir)
    if lfs.symlinkattributes(dir, "mode") ~= "directory" or (lfs.symlinkattributes(stage) and not os.remove(stage)) then
        return false, "看板缓存目录不可用。"
    end
    local time = require("ui/time")
    local task = { deadline = time.now() + time.s(8) }
    local target = targetKey(c, webdav)
    local next_check = time.now() + time.s(1)
    local function valid()
        local current = config()
        local current_server = server()
        if job ~= task or task.cancelled or not current_server
                or targetKey(current, current_server) ~= target then return false end
        if time.now() >= next_check then
            next_check = time.now() + time.s(1)
            if not enoughMemory() then return false end
        end
        if s then return matches(s) end
        return not Device.screen_saver_mode
    end
    local function publish(ok, message)
        if not valid() then return end
        if not ok and message == PNG.unchanged then return end
        if ok and time.now() < task.deadline and enoughMemory() and PNG.cached(stage)
                and (not s or (asleep(s) and Device.powerd:getCapacityHW() >= 20))
                and os.rename(stage, file) then
            local c = config()
            c.downloaded = os.time()
            c.target = target
            save(c)
            if s then
                s.image:free()
                UI:setDirty(s.widget, "full")
            else
                if c.enabled == true and not hook then Board.install(owner) end
                show(c.enabled == true and "看板已更新。" or "图片已验证。勾选「启用锁屏看板」后生效。")
            end
        elseif not s then
            show(time.now() >= task.deadline and "看板下载超时，原图保留。" or message or "未能保存看板，原图保留。")
        end
    end
    local function done(ok, message, deferred)
        if job ~= task then return end
        pcall(publish, ok, message)
        if not deferred then os.remove(stage) end
        job = nil
    end
    local WebDAV = require("inkbridge_webdav")
    local remote = remotePath(c, webdav)
    if not WebDAV._is_safe_remote_path(remote) then return false, "看板路径无效。" end
    job = task
    local ok, stop = pcall(worker.start, function(_,pause)
        local result
        WebDAV.download_file(owner, remote, stage, function(...) result = { ... } end,
            { deadline = task.deadline, valid = valid, max_bytes = 1024 * 1024, pause = pause })
        if not result then return false, "WebDAV 下载未执行。" end
        if not result[1] then return false, result[2] or "WebDAV 下载失败。" end
        return PNG.validate(stage, s and file)
    end, done,
        { deadline = task.deadline, valid = valid, on_reaped=function() os.remove(stage) end })
    if not ok then done(false, "看板下载进程启动失败。") else task.stop = stop end
    return true
end

-- 每次只注册一个任务。宿主在回调返回后才移除队首，下一轮必须等它完成出队。
local function arm(s)
    if not matches(s) or Device.powerd:getCapacityHW() < 20 or not enoughMemory() then return end
    local function wake()
        if session ~= s or s.wake ~= wake then return end
        s.wake = nil
        local function refresh()
            if session ~= s or s.pending ~= refresh then return end
            s.pending = nil
            local ok = pcall(function()
                if not asleep(s) then return end
                arm(s)
                if s.wake then download(s) end
            end)
            if not ok then Board.resume() end
        end
        s.pending = refresh
        if not pcall(UI.nextTick, UI, refresh) then s.pending = nil end
    end
    s.wake = wake
    s.manager:addTask(3600, wake)
end

function Board.suspend()
    if job and not session then cancelJob() end
    local c = config()
    if not hook or c.enabled ~= true or c.hourly ~= true or not canWake() then
        if session then Board.resume() end
        return
    end
    if session and matches(session) then return end
    Board.resume()
    local screen = hook.screen
    local widget = screen.screensaver_widget
    if not widget or not widget.widget or type(widget.widget.free) ~= "function" then return end
    session = { manager = Device.wakeup_mgr, widget = widget, image = widget.widget,
        lock = screen.screensaver_lock_widget, path = path(c) }
    if not pcall(arm, session) then Board.resume() end
end

local function addressDialog()
    local dialog
    dialog = require("inkbridge_material").widget("inputdialog"):new{
        title = "WebDAV 图片路径",
        description = "输入墨桥 WebDAV 同步目录下的相对 PNG 路径，例如 dashboard/portrait.png。更换路径会清除旧图。留空使用默认路径。",
        input = config().path or "dashboard/portrait.png",
        buttons = {{
            { text = "取消", callback = function() UI:close(dialog) end },
            { text = "保存", is_enter_default = true, callback = function()
                local value = dialog:getInputText() or ""
                if value ~= "" and not PNG.validPath(value) then
                    show("请输入 WebDAV 目录下的 PNG 相对路径，例如 dashboard/portrait.png。")
                    return
                end
                UI:close(dialog)
                if value ~= path(config()) then
                    Board.stop()
                    save(value ~= "" and { path = value } or {})
                    os.remove(file)
                    show(value == "" and "已清除看板路径。" or "已保存 WebDAV 路径。请手动获取图片。")
                end
            end },
        }},
    }
    UI:show(dialog)
    dialog:onShowKeyboard()
end

local function toggle()
    local c = config()
    if c.enabled == true then
        Board.stop()
        c.enabled, c.hourly = nil, nil
        save(c)
        show("已关闭看板，恢复原屏保。")
    else
        c.enabled, c.hourly = true, nil
        save(c)
        local ok, installed = pcall(Board.install)
        if not ok or not installed then
            c.enabled = nil
            save(c)
            show("请先确认设备支持 KOReader 屏保并手动获取有效图片。")
            return
        end
        show("已启用缓存看板。每小时刷新仍关闭。")
    end
end

function Board.menu(plugin)
    owner = plugin or owner
    return {
        { text = "启用锁屏看板", checked_func = function() return config().enabled == true end, callback = toggle },
        { text = "WebDAV 图片路径", callback = addressDialog },
        { text = "手动获取图片", callback = function()
            local ok, started, message = pcall(download)
            if not ok or not started then show(ok and message or "无法启动看板任务。") end
        end },
        { text = "锁屏时每小时刷新（实验）", checked_func = function() return config().hourly == true end,
          help_text = "需兼容的定时唤醒和 LIPC 电源接口，并关闭屏保图片自动旋转。会增加耗电；只用已连接的 Wi-Fi，低电量或内存不足时停止。不支持时仍可使用缓存看板。",
          callback = function()
              local c = config()
              if c.hourly == true then Board.resume(); c.hourly = nil
              elseif c.enabled ~= true then show("请先启用锁屏看板。"); return
              elseif not canWake() then show("当前无法定时刷新：需兼容的定时唤醒和 LIPC 电源接口，并关闭屏保图片自动旋转。可继续使用缓存看板。"); return
              else c.hourly = true end
              save(c)
              show(c.hourly and "已开启实验性定时唤醒，仅使用已连接的 Wi-Fi，可能增加耗电。" or "已关闭定时刷新。")
          end },
        { text_func = function()
            local t = config().downloaded
            return type(t) == "number" and os.date("上次获取：%m-%d %H:%M", t) or "尚未获取图片 · 使用说明"
          end, callback = function()
              show("在电脑端生成 PNG 并保存到 WebDAV 目录 → 设置相对路径 → 手动获取图片 → 启用锁屏看板。\n需要 1072×1448、8 位灰度非隔行 PNG，最大 1 MiB。离线保留旧图。")
          end },
    }
end

return Board
