-- 一个临时 Web 后台处理传书和同步目标草稿。网页、管道、二维码均不包含 WebDAV 密码。
local Pairing = {}
-- 时长仅由阅读器选择。0 表示本次不设到期时间，不跨休眠或重启。
local durations = { [5] = "5 分钟", [15] = "15 分钟", [30] = "30 分钟", [60] = "1 小时", [0] = "一直有效" }
function Pairing.durationLabel(minutes)
    return durations[minutes] or durations[5]
end

function Pairing.deadline(minutes)
    if minutes == 0 then return math.huge end
    local time = require("ui/time")
    return time.boottime_or_monotonic() + time.s((durations[minutes] and minutes or 5) * 60)
end
local MAX_BODY = 3584 -- 连同状态字节小于 Linux 的 PIPE_BUF，父进程等子进程退出后才读取。
local limits = { address = 1024, username = 128, url = 512 }

local function valid(s, n)
    return type(s) == "string" and #s <= n and not s:find("[%z\1-\31\127\\]")
        and not s:find("\226\128[\170-\174]") and not s:find("\226\129[\166-\169]")
        and require("util").fixUtf8(s, "") == s
end

local function addressOK(s)
    if not valid(s, limits.address) or s:find("[%s?#]") then return false end
    local host = s:match("^https?://([^/]+)")
    if not host or host:find("@", 1, true) then return false end
    local port = host:match(":(%d+)$")
    if port and (tonumber(port) < 1 or tonumber(port) > 65535) then return false end
    host = host:gsub(":%d+$", "")
    return host:match("^[%w][%w.%-]*$") or host:match("^%[[%x:%.]+%]$")
end

function Pairing.parse(body)
    if #body > MAX_BODY then return end
    local fields = {}
    for pair in (body .. "&"):gmatch("(.-)&") do
        local key, raw = pair:match("^(%a+)=(.*)$")
        if not limits[key] or fields[key] or raw:gsub("%%%x%x", ""):find("%", 1, true) then return end
        local value = raw:gsub("%+", " "):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex,16)) end)
        if not valid(value, limits[key]) then return end
        fields[key] = value:match("^%s*(.-)%s*$")
    end
    if not addressOK(fields.address) or not fields.username or fields.username == "" or fields.username:find(":")
        or not fields.url or fields.url:sub(1,1) ~= "/" or fields.url:find("//", 1, true)
        or fields.url:find("..", 1, true) or (fields.url .. "/"):find("/./", 1, true) then return end
    fields.type = "webdav"
    fields.name = fields.address:match("^https?://([^/]+)")
    if fields.url ~= "/" then fields.url = fields.url:gsub("/$", "") end
    return fields
end

local function escape(s)
    return (s:gsub("&", "&amp;"):gsub('<', '&lt;'):gsub('>', '&gt;'):gsub('"', '&quot;'))
end

local title = escape(require("_meta").inkbridge_title)
local head = [[<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>]] .. title .. [[ · Web 后台</title>
<style>body{background:#f5f6f2;color:#192e2b;font:16px/1.55 system-ui;margin:5vh auto;padding:0 22px;max-width:450px}
header,nav{display:flex;align-items:center;justify-content:space-between}header b{font-size:24px}h1{font-size:22px;margin:18px 0 6px}
small,p{color:#50665f}label{display:block;font-weight:600;margin-top:16px}
input,button,#pick{font:inherit;width:100%;box-sizing:border-box;padding:12px;border-radius:8px;border:1px solid #bacac3;margin-top:6px}
button,#pick{cursor:pointer;text-align:center}button{background:#15584e;color:white;margin:16px 0 8px;font-weight:600;border:0}button:disabled{opacity:.5}
nav{margin:20px 0;padding:4px;background:#e1e9e4;border-radius:12px}nav button{margin:0;background:transparent;color:#48605b;padding:10px}
nav [aria-pressed=true]{background:white;color:#15584e;box-shadow:0 1px 4px #1232}
#pick{display:block;background:white;border:1px dashed #76958b;padding:24px 12px}#info{overflow-wrap:anywhere}progress{width:100%;accent-color:#15584e}
footer{border-top:1px solid #d3ddd6;margin:24px 0;padding-top:14px}</style><header><b>]] .. title .. [[</b><small>Web 后台</small></header>]]

local function form(old)
    old = old or {}
    local a = addressOK(old.address) and old.address or ""
    local u = valid(old.username, limits.username) and old.username or ""
    local d = valid(old.url, limits.url) and ("/" .. old.url:gsub("^/+", "")) or "/"
    return [[<h1>WebDAV 同步目标</h1><small>请勿填写密码或含密钥的链接。提交后后台关闭，请在阅读器核对并输入密码。</small>
<form method="post" autocomplete="off"><label>服务器地址<input name="address" required type="url" maxlength="1024" autocapitalize="off" spellcheck="false" placeholder="https://example.org/dav/" value="]] .. escape(a) .. [["></label>
<label>用户名<input required name="username" maxlength="128" autocapitalize="off" spellcheck="false" value="]] .. escape(u) .. [["></label>
<label>墨桥同步目录<input required name="url" maxlength="512" autocapitalize="off" spellcheck="false" value="]] .. escape(d) .. [["></label>
<small>填写已有目录，如 /InkBridge。地址已含目录时保留 /。</small>
<button>提交配置到阅读器</button></form>]]
end

function Pairing.page(old, session)
    local books = session.root and require("inkbridge_inbox").section(session.nonce)
        or "<p>请先在阅读器的本地书库选择有效目录，再重新开启后台。</p>"
    local config = session.config and form(old) or "<p>请先在阅读器启用 KOReader 云存储插件，再重新开启后台。</p>"
    return head .. [[<nav><button id="files" aria-pressed="true">传书</button><button id="settings" aria-pressed="false">同步配置</button></nav>
<section id="library">]] .. books .. [[</section><section id="dav" hidden>]] .. config .. [[</section>
<footer><small>仅限可信 Wi-Fi · HTTP 明文传输<br>本次有效期：]] .. Pairing.durationLabel(session.minutes) .. [[。更新二维码后请重新扫码。休眠或断网会关闭后台。</small></footer>
<script nonce="]] .. session.nonce .. [[">
const filesTab=document.getElementById('files'),configTab=document.getElementById('settings');
function selectTab(config){document.getElementById('library').hidden=config;document.getElementById('dav').hidden=!config;
filesTab.setAttribute('aria-pressed',!config);configTab.setAttribute('aria-pressed',config)}
filesTab.onclick=()=>selectTab(false);configTab.onclick=()=>selectTab(true);
if(!document.getElementById('book'))selectTab(true);
</script></html>]]
end

-- 只处理单次、定长的同源表单。请求行、头、正文都受总长度与绝对时限约束。
function Pairing.request(data, endpoint, path, page, book, peer)
    local pos = data:find("\r\n\r\n", 1, true)
    if (pos or #data) > 8192 then return 400 end
    if not pos then return end
    local method, target = data:match("^(%u+) ([^ ]+) HTTP/1%.[01]\r\n")
    if target ~= path then return 404 end
    local headers = {}
    for line in data:sub(data:find("\r\n", 1, true) + 2, pos + 1):gmatch("(.-)\r\n") do
        local k, v = line:match("^([%w%-]+):%s*(.*)$")
        if not k or headers[k:lower()] then return 400 end
        headers[k:lower()] = v
    end
    if headers.host ~= endpoint or headers["transfer-encoding"] then return 400 end
    if method == "GET" then return 200, page end
    if method ~= "POST" or headers.origin ~= "http://" .. endpoint then return 403 end
    local len = tonumber((headers["content-length"] or ""):match("^%d+$") or "")
    if book and book.root and headers["content-type"] == "application/octet-stream" then
        return require("inkbridge_inbox").request(book, peer, headers, len, data:sub(pos+4))
    end
    if book and (not book.config or book.offer) then return 403 end
    if headers["content-type"] ~= "application/x-www-form-urlencoded" then return 403 end
    if not len or len > MAX_BODY then return 400 end
    local body = data:sub(pos + 4)
    if #body < len then return end
    if #body ~= len or not Pairing.parse(body) then
        return 400, head .. "<h1>请返回修改</h1>检查地址、用户名及以 / 开头的目录。地址不能含账号、密码、查询参数或片段。"
    end
    return 200, head .. "<h1>已发送，等待确认</h1>后台已关闭。请回到阅读器核对配置，以阅读器的保存结果为准。", body
end

local function reply(client, status, content, nonce)
    content = content or "Invalid request"
    client:settimeout(0.5, "t")
    client:send("HTTP/1.1 " .. status .. (status == 200 and " OK" or " Error") .. "\r\nConnection: close\r\n"
        .. "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: same-origin\r\n"
        .. "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"
        .. (nonce and ("; connect-src 'self'; script-src 'nonce-" .. nonce .. "'") or "") .. "\r\n"
        .. "Content-Length: " .. #content .. "\r\n\r\n" .. content)
end

function Pairing.localIP()
    -- UDP connect 只查询路由，不向外发送数据包。仅绑定局域网 IPv4。
    local s = require("socket").udp()
    if not s then return end
    local ip = s:setpeername("192.0.2.1", 9) and s:getsockname()
    s:close()
    if not ip then return end
    local a,b = ip:match("^(%d+)%.(%d+)%.%d+%.%d+$")
    if a == "10" or a == "192" and b == "168" or a == "172" and tonumber(b) >= 16 and tonumber(b) <= 31 then return ip end
end

function Pairing.memoryOK(mib)
    local f = io.open("/proc/meminfo", "r")
    if not f then return false end
    local text = f:read(2048) or ""
    f:close()
    local available = tonumber(text:match("MemAvailable:%s*(%d+)"))
    local free = tonumber(text:match("MemFree:%s*(%d+)"))
    local inactive = tonumber(text:match("Inactive%(file%):%s*(%d+)"))
    return (available or (free and inactive and free + inactive) or 0) >= mib * 1024
end

-- 以下只在临时子进程内运行。父进程关闭控制管道时，即便有慢连接也会尽快收尾。
local function serve(listener, ctl, ip, endpoint, path, page, book)
    local ffi = require("ffi")
    local time = require("ui/time")
    local signal = ffi.new("struct pollfd[1]")
    signal[0].fd, signal[0].events = ctl, ffi.C.POLLIN
    local now = time.boottime_or_monotonic
    local deadline, check = book and book.deadline or Pairing.deadline(5), now()
    local function active()
        if ffi.C.poll(signal, 1, 0) ~= 0 or now() >= deadline then return false end
        if book and book.transfer_until and now() >= book.transfer_until then return false end
        if now() >= check then
            if Pairing.localIP() ~= ip or not Pairing.memoryOK(28) then return false end
            check = now() + time.s(3)
        end
        return true
    end
    listener:settimeout(0.5)
    local prefix = ip:match("^%d+%.%d+%.%d+%.")
    -- 长时后台不因正常操作累计退出，仍限制连续无效连接。
    local invalid = 0
    while active() and invalid < 64 do
        local client, err = listener:accept()
        if client then
            invalid = invalid + 1
            local peer = client:getpeername()
            local data, finish = "", now() + time.s(3)
            client:settimeout(0.15, "t")
            while peer and peer:sub(1, #prefix) == prefix and active() and now() < finish do
                local chunk, why, partial = client:receive(4096)
                data = data .. (chunk or partial or "")
                local status, html, form = Pairing.request(data, endpoint, path, page, book, peer)
                if status then
                    if book and type(status) == "string" then
                        status, html, form = require("inkbridge_inbox").handle(book, peer, status, html, client, active)
                    end
                    reply(client, status, html, book and book.nonce)
                    if status == 200 then invalid = 0 end
                    if form then client:close(); return form end
                    break
                end
                if why and why ~= "timeout" then break end
            end
            client:close()
        elseif err ~= "timeout" then break end
    end
end

-- Kindle 参照 KOReader HTTP Inspector，额外限定本机地址、同 /24 网段、系统分配的端口。
-- 命令仅由本机数字地址和端口构造，网页不能提供参数。只删除本次成功添加的规则。
function Pairing.run(listener, ctl, ip, port, path, page, kindle, book)
    local rules = {}
    local function add(rule)
        if os.execute("iptables -A " .. rule) ~= 0 then error("firewall") end
        rules[#rules + 1] = rule
    end
    local ok, body = pcall(function()
        if kindle then
            assert(ip:match("^%d+%.%d+%.%d+%.%d+$") and tostring(port):match("^%d+$"))
            local subnet = ip:gsub("%d+$", "0/24")
            add("INPUT -s " .. subnet .. " -d " .. ip .. " -p tcp --dport " .. port .. " -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT")
            add("OUTPUT -s " .. ip .. " -d " .. subnet .. " -p tcp --sport " .. port .. " -m conntrack --ctstate ESTABLISHED -j ACCEPT")
        end
        return serve(listener, ctl, ip, ip .. ":" .. port, path, page, book)
    end)
    listener:close()
    local clean = true
    for i = #rules, 1, -1 do
        local cmd = "iptables -D " .. rules[i]
        if os.execute(cmd) ~= 0 and os.execute(cmd) ~= 0 then clean = false end
    end
    if not clean then return "!" end
    if not ok then return "E" end
    return body and ("+" .. body) or "-"
end

return Pairing
