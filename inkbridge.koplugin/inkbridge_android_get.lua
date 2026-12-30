-- LuaSocket 的 request 外有 C 层 socket.protect，无法直接从 sink 挂起。
-- 使用宿主同一套连接、HTTPS、响应头和分块解码器，仅把等待收包拆成短段。
local function get(request,pause)
    local http = require("socket.http")
    local url = require("socket.url").parse(request.url)
    local scheme = http.schemes[url.scheme]
    if not scheme or not url.host or url.userinfo or request.url:find("[%c]") then return nil end
    local path = url.path or "/"
    if url.params then path = path .. ";" .. url.params end
    if url.query then path = path .. "?" .. url.query end
    local headers = { host = request.headers.Host or url.authority, connection="close",
        ["user-agent"]=http.USERAGENT, ["accept-encoding"]="identity" }
    if request.user and request.password then
        headers.authorization = "Basic " .. require("mime").b64(request.user .. ":" .. request.password)
    end
    local timeouts = require("socketutil")
    timeouts:set_timeout(2,5)
    local conn = http.open(url.host,tonumber(url.port) or scheme.port,scheme.create({}))
    -- 全局超时设置不能跨过协程暂停点。
    timeouts:reset_timeout()
    local sock = conn.c
    local function receive(_,want,initial)
        if type(want)=="number" and want>1024*1024 then return nil,"chunk too large" end
        local prefix=initial
        while true do
            if not pause() then return nil,"cancelled" end
            local data,err,partial = sock:receive(want or "*l",prefix)
            if err~="timeout" and err~="wantread" then return data,err,partial end
            prefix=partial or prefix
            if type(want)~="number" and prefix and #prefix>16384 then return nil,"header too large" end
            if not pause(true) then return nil,"cancelled" end
        end
    end
    local ok,transferred,code,response = pcall(function()
        conn:sendrequestline("GET",path)
        conn:sendheaders(headers)
        assert(sock:settimeout(0.06,"b"))
        assert(sock:settimeout(0.10,"t"))
        conn.c = {receive=receive, close=function() return sock:close() end}
        local status = conn:receivestatusline()
        if status~=200 then return nil,status end
        local metadata=conn:receiveheaders()
        return conn:receivebody(metadata,request.sink),status,metadata
    end)
    pcall(sock.close,sock)
    if ok then return transferred,code,response end
end

return get
