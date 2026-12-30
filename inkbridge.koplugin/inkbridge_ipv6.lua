-- 地址交给系统选择，不缓存、不向外部服务查询。只有用户明确授权后才配置 Kindle 的 wlan0。
local IPv6 = { setting = "inkbridge_ipv6_autoconf" }
local bit = require("bit")
local dir = "/proc/sys/net/ipv6/conf/wlan0/"

local function read(path, limit)
    local file = io.open(path, "r")
    if not file then return end
    local value = file:read(limit)
    file:close()
    return value or ""
end

-- 只接受全球单播和局域网 ULA。排除环回、链路本地、过期或尚未通过重复地址检测的地址。
local function rank(prefix)
    if prefix and prefix >= 0x2000 and prefix < 0x4000 then return 2 end
    if prefix and prefix >= 0xfc00 and prefix < 0xfe00 then return 1 end
    return 0
end

local function formatIP(hex)
    local words = {}
    for word in hex:gmatch("%x%x%x%x") do words[#words+1] = string.format("%x", tonumber(word,16)) end
    return table.concat(words, ":")
end

function IPv6.select(data, interface)
    local best, score = nil, 0
    for line in data:gmatch("[^\n]+") do
        local hex, scope, flags, name = line:match("^(%x+)%s+%x+%s+%x+%s+(%x+)%s+(%x+)%s+(%S+)$")
        if name == interface and scope == "00" and #hex == 32 and bit.band(tonumber(flags,16), 0x6c) == 0 then
            local priority = rank(tonumber(hex:sub(1,4),16))
            if priority > score then best, score = hex, priority end
        end
    end
    if best then return formatIP(best) end
end

local function onKindle()
    local ok, device = pcall(require, "device")
    return ok and device.isKindle and device:isKindle()
end

local function controls()
    local values = {}
    for _, name in ipairs({"forwarding", "accept_ra", "autoconf", "disable_ipv6"}) do
        local value = (read(dir .. name, 8) or ""):match("^([012])%s*$")
        if not value then return end
        values[name] = value
    end
    if values.forwarding == "0" then return values end
end

local function routeIP(sock)
    -- 仅向内核查询缺省源地址，目的地址是文档保留地址，不做 DNS 查询或 send。
    if sock:setpeername("2001:db8::1", 9) then
        local ip = sock:getsockname()
        if ip and rank(tonumber(ip:match("^([%x]+):") or "", 16)) > 0 then return ip end
    end
end

function IPv6.status()
    local ok, socket = pcall(require, "socket")
    if not ok or not socket.udp6 then return nil, "网络库不支持 IPv6" end
    local sock, err = socket.udp6()
    if not sock then
        if err == "Address family not supported by protocol" then return nil, "系统内核不支持 IPv6" end
        return nil, "无法创建 IPv6 套接字"
    end
    local kindle = onKindle()
    local iface = kindle and "wlan0" or require("ui/network/manager").interface
    local data = iface and read("/proc/net/if_inet6", 8192)
    local ip
    if data then
        sock:close()
        ip = IPv6.select(data, iface)
    else
        local found, address = pcall(routeIP, sock)
        sock:close()
        if found then ip = address end
    end
    if ip then return ip end
    local config = kindle and controls()
    if config and (config.disable_ipv6 == "1" or config.accept_ra == "0" or config.autoconf == "0") then
        return nil, "Wi-Fi 的 IPv6 自动配置已关闭", config
    end
    return nil, "尚未取得可用的 IPv6 地址", nil, true
end

local function write(name, value)
    local native = require("ffi/util")
    if not native.writeToSysfs or not native.writeToSysfs(value, dir .. name) then return false end
    return (read(dir .. name, 8) or ""):match("^([012])%s*$") == value, true
end

-- 仅在已授权的 Kindle 上启用主机模式的无状态自动配置。保留 accept_ra=2，最后启用接口。
-- 地址探测与分配由内核异步完成。这里不等待路由通告，不启动 DHCP、轮询或外部命令。
function IPv6.configure()
    if G_reader_settings:readSetting(IPv6.setting) ~= true or not onKindle() then return end
    local ip, reason, config, waiting = IPv6.status()
    -- 第三个返回值：true 已取得地址，false 等待接口或地址，nil 不再调度。
    if ip then return ip, nil, true end
    if waiting then return reason, nil, false end
    if not config then return reason end
    local changed = {}
    for _, name in ipairs({"accept_ra", "autoconf", "disable_ipv6"}) do
        local target = name == "disable_ipv6" and "0" or "1"
        if config[name] ~= target and config[name] ~= "2" then
            local verified, written = write(name, target)
            if written then changed[#changed+1] = name end
            if not verified then
                -- 写成功但回读失败时，当前这一项也需要撤回。
                local restored = true
                for i = #changed, 1, -1 do
                    if not write(changed[i], config[changed[i]]) then restored = false end
                end
                if not restored then return "IPv6 设置未完全恢复，请检查 Wi-Fi 设置。", false end
                return "无法启用 IPv6 自动配置，请检查系统权限。", false
            end
        end
    end
    return "已启用自动配置。请稍后在同步状态查看地址。", nil, false
end

-- Kindle 唤醒时 wlan0 可能尚未出现，也可能先读到重建前的地址。
-- 只保留一个任务；首次延迟核对后，有地址即停。没有地址也不重置接口。
local pending
function IPv6.cancel()
    if pending then
        require("ui/uimanager"):unschedule(pending)
        pending = nil
    end
end

function IPv6.reconnect()
    IPv6.cancel()
    local message, success, initial = IPv6.configure()
    if initial == nil then return message, success end
    local ui = require("ui/uimanager")
    local delays, index = { 2, 4, 8, 16 }, 1
    local function check()
        if pending ~= check then return end
        pending = nil
        local _, _, ready = IPv6.configure()
        index = index + 1
        if ready == false and delays[index] then
            pending = check
            ui:scheduleIn(delays[index], check)
        end
    end
    pending = check
    ui:scheduleIn(delays[1], check)
    return message, success
end

-- LuaSocket 3.1 的默认 Host 会丢失 IPv6 方括号。只修正墨桥自行构造的请求。
function IPv6.host(address)
    local host = type(address) == "string" and address:match("^https?://([^/]+)")
    if host and (host:match("^%[[%x:%.]+%]$") or host:match("^%[[%x:%.]+%]:%d+$")) then return host end
end

return IPv6
