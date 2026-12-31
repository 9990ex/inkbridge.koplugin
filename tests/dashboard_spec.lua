-- 锁屏看板的纯逻辑回归：路径边界、PNG 格式校验和 WebDAV 大小上限。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end

local lfs = {}
package.loaded["libs/libkoreader-lfs"] = lfs
package.loaded["ffi"] = { C = { free = function() end } }
package.loaded["ffi/png"] = {
    decodeFromFile = function()
        return true, { data = "buffer", width = 1072, height = 1448, ncomp = 1 }
    end,
}
local PNG = require("inkbridge_dashboard_png")
for _, path in ipairs({ "dashboard/portrait.png", "a/b/看板.PNG", "x-1/data.png" }) do
    check("接受安全 PNG 相对路径 " .. path, PNG.validPath(path))
end
for _, path in ipairs({ "", "/dashboard/portrait.png", "../portrait.png", "dashboard/../portrait.png",
    "dashboard/.hidden.png", "dashboard/a b.png", "dashboard/a?b.png", "dashboard/a.jpg" }) do
    check("拒绝非法 PNG 相对路径 " .. path, not PNG.validPath(path))
end

local old_open = io.open
local old_lfs = lfs.symlinkattributes
local files = { stage = PNG._header_for_tests .. string.rep("x", 100) }
lfs.symlinkattributes = function(path, mode)
    if mode == "mode" then return files[path] and "file" end
end
io.open = function(path, mode)
    if mode == "rb" and files[path] then
        local value = files[path]
        return {
            seek = function(_, where) return where == "end" and #value or 0 end,
            read = function(_, n) return value:sub(1, n) end,
            close = function() end,
        }
    end
end
local cached = PNG.cached("stage")
check("PNG 头部和大小校验通过", cached)
check("PNG 解码和尺寸校验通过", PNG.validate("stage"))
io.open, lfs.symlinkattributes = old_open, old_lfs

local now, scenario, bytes, writes, result
package.loaded["inkbridge_state"] = {}
package.loaded["ui/uimanager"] = {}
package.loaded["ui/event"] = {}
for _, name in ipairs({ "infomessage", "confirmbox", "buttondialog" }) do
    package.loaded["ui/widget/" .. name] = {}
end
package.loaded["util"] = { urlEncode = function(value) return value end }
package.loaded["ui/time"] = { now = function() return now end, s = function(n) return n end }
package.loaded["libs/libkoreader-lfs"] = { symlinkattributes = function() end }
package.loaded["socketutil"] = { set_timeout = function() end, reset_timeout = function() end,
    SINK_TIMEOUT_CODE = "timeout", FILE_BLOCK_TIMEOUT = 3, FILE_TOTAL_TIMEOUT = 8 }
package.loaded["socket.http"] = { request = function(request)
    for _, chunk in ipairs(scenario == "oversize" and { string.rep("x", 800000), string.rep("y", 400000) }
            or { "abc" }) do
        now = now + 1
        if not request.sink(chunk) then return nil, "sink failed" end
    end
    return 1, 200, { ["content-length"] = tostring(bytes) }
end }
io.open = function(_, mode)
    if mode ~= "wb" then return end
    return { write = function(_, chunk) writes = writes + #chunk; return true end,
        close = function() return true end }
end
local WebDAV = require("inkbridge_webdav")
local provider = { run = function(callback) callback() end }
local plugin = { server = { type = "webdav", address = "http://test.invalid", url = "books" },
    ui = { cloudstorage = { providers = { webdav = provider } } } }
local function fetch(kind)
    now, scenario, bytes, writes, result = 0, kind, 0, 0, nil
    WebDAV.download_file(plugin, "books/dashboard/portrait.png", "stage", function(...) result = { ... } end,
        { deadline = 10, max_bytes = 1024 * 1024 })
end
fetch("oversize")
check("WebDAV 看板超过 1 MiB 时失败", result and not result[1])
check("WebDAV 看板超限在写盘前停止", writes == 800000)
io.open = old_open

-- 不依赖型号，只按屏保能力接管；默认关闭且不注册唤醒任务。
do
    local settings, messages, added, removed = {}, {}, 0, 0
    local device = {
        model = "KindlePaperWhite6",
        supportsScreensaver = function() return true end,
        powerd = {},
        wakeup_mgr = {
            addTask = function() added = added + 1 end,
            removeTasks = function() removed = removed + 1 end,
        },
    }
    local calls = 0
    local original = function() calls = calls + 1 end
    local screen = { setup = original }
    package.loaded.device = device
    package.loaded.datastorage = { getSettingsDir = function() return "board-test" end }
    package.loaded["ui/uimanager"] = { show = function(_, widget) messages[#messages + 1] = widget.text end }
    package.loaded.inkbridge_material = { widget = function()
        return { new = function(_, value) return value end }
    end }
    package.loaded["ui/screensaver"] = screen
    package.loaded["apps/reader/readerui"] = { instance = {} }
    G_reader_settings = {
        readSetting = function(_, k) return settings[k] end,
        saveSetting = function(_, k, v) settings[k] = v end,
        isTrue = function(_, k) return settings[k] == true end,
    }
    local board = require("inkbridge_dashboard")
    local plugin = { server = { type = "webdav", address = "http://test.invalid", url = "books" } }
    local old_cached = PNG.cached
    PNG.cached = function() return true end
    local menu = board.menu(plugin)
    check("先选图片再启用看板", menu[1].text == "WebDAV 图片路径" and menu[2].text == "手动获取图片" and menu[3].text == "启用锁屏看板")
    check("默认不开启看板", not menu[3].checked_func())
    check("默认不开启定时刷新", not menu[4].checked_func())
    check("默认不接管屏保", not board.install(plugin) and screen.setup == original)
    board.suspend(); board.suspend(); board.resume()
    check("默认休眠不注册唤醒任务", added == 0 and removed == 0)
    menu[4].callback()
    check("未启用看板不能开启定时刷新", not menu[4].checked_func() and added == 0)
    menu[3].callback()
    check("没有首图时启用失败并保持关闭", not menu[3].checked_func() and screen.setup == original)
    for _, model in ipairs({ "KindlePaperWhite6", "KindlePaperWhite3", "Kobo", "Emulator", "Unknown" }) do
        device.model = model
        local c = { enabled = true, downloaded = 1,
            target = table.concat({ plugin.server.address, "", "books", "dashboard/portrait.png" }, "\31") }
        settings.inkbridge_dashboard = c
        check(model .. " 已启用配置可以恢复缓存看板", board.install(plugin) and screen.setup ~= original)
        screen:setup()
        check(model .. " 普通屏保使用看板文件", screen.image_file == "board-test/inkbridge/dashboard/current.png")
        local reboot_calls = calls
        screen:setup("reboot")
        check(model .. " 重启沿用宿主屏保", calls == reboot_calls + 1)
        local before = calls
        c.enabled = nil
        screen:setup()
        check(model .. " 配置关闭后不再接管", calls == before + 1)
        board.stop()
        check(model .. " 停用恢复原屏保方法", screen.setup == original)
    end
    settings.inkbridge_dashboard = { downloaded = 1,
        target = table.concat({ plugin.server.address, "", "books", "dashboard/portrait.png" }, "\31") }
    menu = board.menu(plugin)
    menu[3].callback()
    check("手动开启缓存看板成功", menu[3].checked_func() and screen.setup ~= original)
    check("开启缓存看板不顺带开启定时刷新", not menu[4].checked_func())
    menu[4].callback()
    check("缺少兼容电源接口时不启用定时刷新", not menu[4].checked_func() and added == 0)
    check("缺少接口明确提示可用缓存看板", messages[#messages]:find("可继续使用缓存看板", 1, true))
    menu[3].callback()
    check("手动关闭恢复屏保且清除刷新开关", not menu[3].checked_func()
        and not menu[4].checked_func() and screen.setup == original)
    device.supportsScreensaver = function() return false end
    menu = board.menu(plugin)
    menu[3].callback()
    check("不支持宿主屏保时启用失败且不伪装成功", not menu[3].checked_func() and screen.setup == original)
    device.supportsScreensaver = nil
    settings.inkbridge_dashboard.enabled = true
    check("缺少屏保能力接口时安全拒绝接管", not board.install(plugin) and screen.setup == original)
    board.stop()
    PNG.cached = old_cached
end

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
