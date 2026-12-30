-- 整书流式下载：只用内存文件和HTTP桩，不连接用户云端。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
dofile("tests/material_business_stub.lua")
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end
package.loaded["inkbridge_state"] = {}
package.loaded["ui/uimanager"] = {}
package.loaded["ui/event"] = {}
for _, name in ipairs({ "infomessage", "confirmbox", "buttondialog" }) do
    package.loaded["ui/widget/" .. name] = {}
end
package.loaded["util"] = { urlEncode = function(value) return value end }
local now, exists, scenario, bytes, closes, requests, resets, sink_calls, progress_bytes
package.loaded["ui/time"] = { now = function() return now end, s = function(n) return n end }
package.loaded["libs/libkoreader-lfs"] = { symlinkattributes = function() return exists end }
package.loaded["socketutil"] = {
    set_timeout = function() end, reset_timeout = function() resets = resets + 1 end,
    SINK_TIMEOUT_CODE = "timeout",
}
package.loaded["socket.http"] = { request = function(request)
    requests = requests + 1
    check("整书请求仅GET", request.method == "GET")
    if scenario == "exception" then error("网络异常") end
    for _, chunk in ipairs(scenario == "oversize" and { "abc", "def", "ghi" } or { "abc" }) do
        now = now + 1
        sink_calls = sink_calls + 1
        if scenario == "timeout" then now = 20 end
        local ok = request.sink(chunk)
        if not ok then return nil, "sink failed" end
    end
    if scenario == "transport" then return nil, 200 end
    return 1, scenario == "http" and 403 or 200,
        { ["content-length"] = scenario == "length" and "99" or tostring(bytes), etag = '"v1"' }
end }
local old_open = io.open
io.open = function(_, mode)
    assert(mode == "wb")
    return { write = function(_, chunk)
        if scenario == "write" then return nil end
        bytes = bytes + #chunk; return true
    end, close = function() closes = closes + 1; return scenario ~= "close" end }
end
local WebDAV = require("inkbridge_webdav")
local provider = { run = function(cb) cb() end }
local original_base = {}; provider.base = original_base
local plugin = { server = { type = "webdav", address = "http://test.invalid", url = "books" },
    ui = { cloudstorage = { providers = { webdav = provider } } } }
local function run(kind, size, path)
    now, exists, scenario, bytes, closes, requests, resets, sink_calls = 0, nil, kind, 0, 0, 0, 0, 0
    if kind == "exists" then exists = { mode = "file" } end
    local result, callbacks
    callbacks = 0
    progress_bytes = 0
    WebDAV.download_file(plugin, path or "books/test.txt", "stage", function(...)
        result = { ... }; callbacks = callbacks + 1
    end, { size = size, max_bytes=not size and 4 or nil, deadline = 10, valid = function() return kind ~= "cancel" end,
        progress = function(received, total)
            check("进度只报告已写入且未超限字节", received == bytes and (not total or received <= total))
            progress_bytes = received
        end })
    check("只回调一次 " .. kind, callbacks == 1)
    check("恢复共享provider配置 " .. kind, provider.base == original_base)
    return result
end
local result = run("success", 3)
check("完整下载返回ETag并关闭文件", result[1] and result[3] == '"v1"' and bytes == 3 and closes == 1 and resets == 1)
check("成功下载报告全部字节", progress_bytes == 3)
result = run("oversize", 3)
check("超出书目大小前停止写盘", not result[1] and bytes == 3 and sink_calls == 2 and closes == 1)
result=run("oversize",nil)
check("书目无大小时仍按独立预算拒绝超限块",not result[1] and bytes==3 and sink_calls==2 and closes==1)
for _, kind in ipairs({ "transport", "exception", "http", "write", "close", "length", "timeout" }) do
    result = run(kind, 3)
    check("失败不误报成功且完整关闭 " .. kind, not result[1] and closes == 1 and resets == 1)
end
for _, kind in ipairs({ "exists", "cancel" }) do
    result = run(kind, 3)
    check("已占用或取消不发GET " .. kind, not result[1] and requests == 0)
end
result = run("invalid", 3, "../other.txt")
check("拒绝路径越界且不发GET", not result[1] and requests == 0)
io.open = old_open
print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
