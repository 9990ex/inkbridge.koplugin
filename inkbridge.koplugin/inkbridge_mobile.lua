-- 一个二维码对应一个临时 Web 后台。关闭监听后才进入 WebDAV 验证。
local UI = require("ui/uimanager")
local Device = require("device")
local time = require("ui/time")
local native = require("ffi/util")
local ffi = require("ffi")
local Material = require("inkbridge_material")
local Pairing = require("inkbridge_pairing")
local Mobile = {}
local KEY = "inkbridge_webdav_server"
local current, receiver

local function notify(text)
    UI:show(Material.widget("infomessage"):new{ text = text, timeout = 5 })
end

local function disconnect(s)
    if s.gate then
        ffi.C.close(s.gate[1])
        ffi.C.close(s.gate[0])
        s.gate = nil
    end
    if s.control then
        ffi.C.close(s.control)
        s.control = nil
        s.stopped = time.boottime_or_monotonic()
    end
end

local function closeWindow(s)
    local widget = s.widget
    s.widget, s.progress, s.bytes = nil, nil, nil
    if widget then UI:close(widget) end
end

function Mobile.stop(skip_refresh)
    local s = current
    if not s then return end
    current = nil
    disconnect(s)
    if s.cancel then s.cancel("已取消验证。") end
    closeWindow(s)
    if skip_refresh ~= true and s.received and s.refresh then pcall(s.refresh) end
end

local function display(s, kind, options)
    local w = Material.widget(kind):new(options)
    local closed = w.onCloseWidget
    function w:onCloseWidget(...)
        if current == s and s.widget == self then
            s.widget = nil
            Mobile.stop()
        end
        return closed(self, ...)
    end
    s.widget = w
    UI:show(w)
    return w
end

-- 只读探测指定目录，要求返回 WebDAV 集合，避免把普通登录页当作成功。
function Mobile.test(server)
    local socketutil = require("socketutil")
    local xml = [[<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>]]
    local dir = require("util").urlEncode(server.url:gsub("^/+", ""), "/")
    local chunks, total = {}, 0
    socketutil:set_timeout(4, 8)
    local ok, success, code = pcall(function()
        return require("socket.http").request{
            url = server.address:gsub("/+$", "") .. "/" .. dir .. (dir ~= "" and "/" or ""),
            method = "PROPFIND", user = server.username, password = server.password, redirect = false,
            headers = { Host = require("inkbridge_ipv6").host(server.address), Depth = "0",
                ["Content-Type"] = "application/xml", ["Content-Length"] = #xml },
            source = require("ltn12").source.string(xml),
            sink = function(chunk)
                if chunk then
                    total = total + #chunk
                    if total > 65536 then return nil, "too large" end
                    chunks[#chunks+1] = chunk
                end
                return 1
            end,
        }
    end)
    socketutil:reset_timeout()
    if not ok or not success or total > 65536 then return false, "连接失败，请核对网络和地址。" end
    if code == 401 or code == 403 then return false, "请核对用户名、密码和目录权限。" end
    if code == 404 then return false, "找不到目录，请先在服务器上创建。" end
    local data = table.concat(chunks)
    if code == 207 and data:find("<[%w_%-]*:?multistatus[%s>]") and data:find("<[%w_%-]*:?collection[%s/>]") then
        return true
    end
    return false, "未确认 WebDAV 目录，请核对地址及目录。"
end

local function unchanged(s)
    if current ~= s or s.plugin.server ~= s.original or G_reader_settings:readSetting(KEY) ~= s.original then return false end
    if s.original then
        for k,v in pairs(s.old) do if s.original[k] ~= v then return false end end
        for k,v in pairs(s.original) do if s.old[k] ~= v then return false end end
    end
    return true
end

local function testAndSave(s, server)
    if not unchanged(s) or not Pairing.memoryOK(45) then
        Mobile.stop(); notify("配置已变化或内存不足，未保存。")
        return
    end
    display(s, "infomessage", { text = "正在验证 WebDAV 目录…\n轻触取消" })
    local function done(ok, error_text)
        if current ~= s then return end
        s.cancel = nil
        local saved = ok and unchanged(s) and pcall(function()
            G_reader_settings:saveSetting(KEY, server)
            s.plugin.server = server
        end)
        Mobile.stop()
        notify(saved and "已验证目录并保存墨桥同步目标。" or ("未保存。" .. (error_text or "配置已变化或保存失败。")))
    end
    local ok, cancel = pcall(require("inkbridge_download_worker").start, function() return Mobile.test(server) end,
        done, { deadline = time.now() + time.s(12), valid = function() return unchanged(s) end })
    if ok then s.cancel = cancel else done(false, "无法启动连接测试。") end
end

local function password(s, server, reuse)
    local dialog
    dialog = display(s, "inputdialog", {
        title = "WebDAV 密码", text_type = "password", input = "",
        input_hint = reuse and "留空沿用原密码" or "在阅读器输入密码",
        buttons = {{
            { id = "close", text = "取消", callback = Mobile.stop },
            { id = "save", text = "测试并保存", is_enter_default = true, callback = function()
                if current ~= s or s.widget ~= dialog then return end
                local value = dialog:getInputText()
                if value == "" and not reuse then notify("请输入 WebDAV 密码。") return end
                server.password = value == "" and s.old.password or value
                closeWindow(s)
                testAndSave(s, server)
            end },
        }},
    })
    dialog:onShowKeyboard()
end

local function review(s, server)
    local reuse = s.old.type == "webdav" and s.old.address == server.address and s.old.username == server.username
        and type(s.old.password) == "string" and s.old.password ~= ""
    local warning = server.address:match("^http:") and "\n注意：该 WebDAV 使用 HTTP，密码会明文传到服务器。\n" or ""
    local viewer
    viewer = display(s, "textviewer", {
        title = "核对手机配置",
        text = "请仔细核对服务器，确认后才会连接。\n" .. warning .. "\n服务器\n" .. server.address
            .. "\n\n用户名\n" .. server.username .. "\n\n墨桥同步目录\n" .. server.url
            .. "\n\n" .. (reuse and "密码留空可沿用原密码。" or "请在阅读器上输入密码。")
            .. "\n仅修改墨桥同步目标，不修改书库或系统云存储列表。",
        buttons_table = {{
            { text = "取消", callback = Mobile.stop },
            { text = "确认地址", callback = function()
                if current ~= s or s.widget ~= viewer then return end
                closeWindow(s)
                password(s, server, reuse)
            end },
        }},
    })
end

local function token()
    local random = assert(io.open("/dev/urandom", "rb"))
    local bytes = random:read(16)
    random:close()
    assert(bytes and #bytes == 16)
    return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function bookPrompt(s, body)
    local offer = assert(require("inkbridge_inbox").parse(body))
    closeWindow(s)
    local dialog
    dialog = display(s, "confirmbox", {
        text = "接收这本书？\n\n" .. offer.name .. "\n" .. offer.size .. " 字节\n\n保存到：" .. s.root,
        cancel_text = "拒绝", ok_text = "接收",
        ok_callback = function()
            if current ~= s or s.widget ~= dialog then return end
            s.widget = nil
            local widgets, update = require("inkbridge_download_progress").receiver(offer.size)
            -- 父进程保留读端，避免对端意外退出时写入触发 SIGPIPE。每本书只发一个字节。
            if not Pairing.memoryOK(45) or not native.writeToFD(s.gate[1], "\1") then
                Mobile.stop(); notify("内存不足或接收已结束。") return
            end
            display(s, "confirmbox", { icon = "move.down", text = "正在接收…\n" .. offer.name, _added_widgets = widgets,
                no_ok_button = true, cancel_text = "取消接收" })
            s.progress = update
        end,
    })
end

local openQR, showQR

local function receive(s, listener, ip, port, path)
    local session = { root = s.root, config = s.config, nonce = token(), token = token,
        minutes = s.minutes, deadline = Pairing.deadline(s.minutes) }
    local page = Pairing.page(s.old, session)
    if s.root then
        local gate = ffi.new("int[2]")
        assert(ffi.C.pipe(gate) == 0)
        s.gate = gate
    end
    local kindle = Device:isKindle()
    local pid, fd, ctl = native.runInSubProcess(function(_, output, control)
        if s.gate then
            ffi.C.close(s.gate[1])
            session.gate, session.output = s.gate[0], output
        end
        local result = Pairing.run(listener, control, ip, port, path, page, kindle, session)
        native.writeToFD(output, result, true)
    end, "bidi")
    if not pid then error("无法启动扫码服务") end
    receiver, s.control = s, ctl
    local now = time.boottime_or_monotonic
    local deadline = session.deadline
    local result = ""
    local function poll()
        local done = native.isSubProcessDone(pid)
        -- 确认、进度和完成回执以 NUL 分隔；同一轮只绘制最新采样。
        if done or s.root then
            local n = native.getNonBlockingReadSize(fd) or 0
            if n > 0 and #result+n <= 4096 then
                local buf = ffi.new("char[?]",n)
                local size = tonumber(ffi.C.read(fd,buf,n))
                if size > 0 then result = result .. ffi.string(buf,size) end
            end
            local split = result:find("\0",1,true)
            while split do
                local kind, body = result:sub(1,1), result:sub(2,split-1)
                result = result:sub(split+1)
                split = result:find("\0",1,true)
                if current == s and not s.renewing then
                    if kind == ">" and s.progress then
                        s.bytes = tonumber(body)
                    elseif kind == "=" then
                        s.received = (s.received or 0) + 1
                        if not done and not split then
                            closeWindow(s)
                            if not pcall(showQR, s, ip, port, path) then Mobile.stop() end
                        end
                    elseif kind == "?" and not done and not pcall(bookPrompt, s, body) then Mobile.stop() end
                end
            end
        end
        if not done then
            if current == s and not s.renewing and now() >= deadline then Mobile.stop(); notify("二维码已过期。") end
            if current == s and s.widget and s.progress and s.bytes then
                local ok, changed = pcall(s.progress, s.bytes)
                if not ok then s.progress = nil
                elseif changed then UI:setDirty(s.widget, "ui", s.widget.movable.dimen) end
            end
            -- 优先让子进程自行撤销端口规则。系统命令异常卡住时不无限唤醒 UI。
            if s.stopped and now() - s.stopped > time.s(8) then
                if not s.killed then
                    native.terminateSubProcess(pid)
                    s.killed = now()
                elseif now() - s.killed > time.s(2) then
                    ffi.C.close(fd)
                    if current == s then Mobile.stop() end
                    notify("接收进程未退出，请重启阅读器后重试。")
                    return
                end
            end
            UI:scheduleIn((s.stopped or s.progress) and 0.4 or 0.8, poll)
            return
        end
        receiver = nil
        disconnect(s)
        ffi.C.close(fd)
        if result == "!" or result == "" or s.killed then
            if current == s then Mobile.stop() end
            notify("服务异常退出，请检查临时端口规则或重启阅读器。")
        elseif current == s and s.renewing then
            -- 旧进程已退出并撤回临时规则。忽略换码时刚到的旧申请或配置草稿。
            closeWindow(s)
            s.renewing, s.stopped = nil, nil
            openQR(s)
        elseif current == s and result:sub(1,2) == "+#" then
            Mobile.stop()
            notify(result:sub(3))
        elseif current == s then
            local server = result:sub(1,1) == "+" and Pairing.parse(result:sub(2))
            closeWindow(s)
            if s.config and server and unchanged(s) and now() < deadline then review(s, server)
            else Mobile.stop(); notify("扫码已结束。请检查 Wi-Fi、设备权限或重新开启。") end
        end
    end
    UI:scheduleIn(0.4, poll)
end

showQR = function(s, ip, port, path)
    local size = math.floor(math.min(Device.screen:getWidth(), Device.screen:getHeight()) * 0.52)
    local qr = require("ui/widget/qrwidget"):new{ text = "http://" .. ip .. ":" .. port .. path,
        width = size, height = size, scale_factor = 1 }
    assert(qr.image)
    local frame = require("ui/widget/container/framecontainer"):new{
        padding = math.ceil(size / 9), bordersize = 0, background = require("ffi/blitbuffer").COLOR_WHITE, qr,
    }
    local dialog
    dialog = display(s, "confirmbox", {
        icon = "wifi", text = "Web 后台" .. (s.received and " · 已保存 " .. s.received .. " 本" or " · 手机扫码")
            .. "\n同一 Wi-Fi · " .. Pairing.durationLabel(s.minutes) .. "\n" .. ip .. ":" .. port,
        cancel_text = "关闭后台", ok_text = "更新二维码", keep_dialog_open = true,
        _added_widgets = {frame},
        ok_callback = function()
            if current ~= s or s.widget ~= dialog or s.renewing then return end
            -- 等旧进程清理完毕再开启，连点不会启动多个端口。
            s.renewing = true
            disconnect(s)
        end,
    })
end

local function start(s)
    if not Pairing.memoryOK(45) then Mobile.stop(); notify("可用内存不足，暂不开启扫码。") return end
    if s.config and not unchanged(s) then Mobile.stop(); notify("同步配置已变化，请重新开启后台。") return end
    local ip = Pairing.localIP()
    if not ip then Mobile.stop(); notify("请先连接有局域网 IPv4 地址的 Wi-Fi。") return end
    local path = "/" .. token()
    local listener = assert(require("socket").bind(ip, 0, 3))
    local ok = pcall(function()
        local _, port = listener:getsockname()
        receive(s, listener, ip, port, path)
        showQR(s, ip, port, path)
    end)
    listener:close()
    assert(ok)
end

openQR = function(s)
    if current ~= s or receiver then return end
    if not pcall(start, s) then Mobile.stop(); notify("无法开启扫码，请检查网络和二维码组件。") end
end

function Mobile.open(plugin, refresh)
    if current or receiver then notify("已有扫码任务，请结束后重试。") return end
    if Device:isAndroid() or not native.runInSubProcess then notify("Web 后台需要支持子进程的阅读器，Android 暂不支持作为接收端。") return end
    if not Pairing.memoryOK(45) then notify("可用内存不足，暂不开启扫码。") return end
    local s = { plugin = plugin, refresh = refresh }
    local folder = require("inkbridge_library_download").root(plugin)
    local root = folder and native.realpath(folder)
    if root and root ~= "/" and not (root .. "/"):find("^/tmp/") and not (root .. "/"):find("^/var/tmp/")
            and (not Device:isKindle() or root:find("^/mnt/us/"))
            and require("libs/libkoreader-lfs").symlinkattributes(root,"mode") == "directory" then
        s.root = root
    end
    local cloud = plugin.ui and plugin.ui.cloudstorage
    if cloud and cloud.providers and cloud.providers.webdav then
        s.config = true
        s.original, s.old = G_reader_settings:readSetting(KEY), {}
        if type(s.original) == "table" then for k,v in pairs(s.original) do s.old[k] = v end end
    end
    if not s.root and not s.config then notify("请先选择本地书库目录或启用 KOReader 云存储插件。") return end
    local intro = "Web 后台\n\n仅在可信 Wi-Fi 使用，HTTP 明文传输。"
        .. (s.root and "扫码可传书，接收前在阅读器确认。" or "")
        .. (s.config and "扫码者可查看和编辑 WebDAV 地址、用户名和目录，密码只在阅读器输入。" or "")
    current = s
    local dialog
    local function choice(minutes)
        return { text = Pairing.durationLabel(minutes), callback = function()
            if current ~= s or receiver or s.widget ~= dialog then return end
            s.minutes = minutes
            s.widget = nil -- ConfirmBox 在回调后自行关闭。
            openQR(s)
        end }
    end
    dialog = display(s, "confirmbox", {
        icon = "wifi", text = intro .. "\n\n"
            .. (Device:isKindle() and "将临时对同网段放行一个端口。" or "")
            .. "休眠或断网会关闭后台。\n\n选择有效期并开启：",
        no_ok_button = true, cancel_text = "取消", other_buttons_first = true,
        other_buttons = { { choice(5), choice(15), choice(30) }, { choice(60), choice(0) } },
    })
end

return Mobile
