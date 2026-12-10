-- 子进程监控、取消与超时：模拟原生进程接口，避免实际fork。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end
local ticks, clock, exited, reply, killed, child, valid, spawned
package.loaded["ui/uimanager"] = { scheduleIn = function(_, _, fn) ticks[#ticks + 1] = fn end }
package.loaded["ui/time"] = { now = function() return clock end, s = function(n) return n end }
package.loaded["ffi/util"] = {
    runInSubProcess = function(fn) child = fn; if spawned then return 42, 7 end end,
    writeToFD = function(_, value) reply = value end,
    isSubProcessDone = function() return exited end,
    terminateSubProcess = function() killed = killed + 1 end,
    readAllFromFD = function() return reply end,
}
local Worker = require("inkbridge_download_worker")
for _, kind in ipairs({ "success", "error", "cancel", "timeout", "changed", "empty", "spawn" }) do
    ticks, clock, exited, reply, killed, child, valid, spawned = {}, 0, false, "", 0, nil, true, kind ~= "spawn"
    local result, calls = nil, 0
    local cancel = Worker.start(function()
        if kind == "error" then error("不能泄露的异常") end
        return true
    end, function(...) result = { ... }; calls = calls + 1 end,
        { deadline = 10, valid = function() return valid end })
    if kind ~= "spawn" then
        check("子进程未完成不提前回调 " .. kind, calls == 0)
        if kind == "cancel" then cancel() end
        if kind == "timeout" then clock = 11 end
        if kind == "changed" then valid = false end
        table.remove(ticks, 1)()
        check("子进程未退出继续调度 " .. kind, #ticks == 1 and calls == 0)
        if kind ~= "empty" then child(nil, 8) end
        exited = true
        local poll = table.remove(ticks, 1); poll(); poll(); cancel()
    end
    check("只回调一次 " .. kind, calls == 1)
    check("成功或错误结果准确 " .. kind, result[1] == (kind == "success"))
    if kind == "cancel" or kind == "timeout" or kind == "changed" then
        check("取消超时目标变化终止进程 " .. kind, killed > 0)
    end
    if kind == "error" then check("异常不外泄原始消息", not result[2]:find("不能泄露", 1, true)) end
end

ticks, clock, exited, killed, valid, spawned = {}, 0, false, 0, true, true
local samples = {}
package.loaded["libs/libkoreader-lfs"] = { attributes = function(path, key)
    check("只读取暂存文件大小", path == "stage" and key == "size")
    return 512
end }
local stop_progress = Worker.start(function() return true end, function() end,
    { deadline = 10, valid = function() return true end, stage_path = "stage", total_bytes = 1024,
        progress = function(bytes, total) samples[#samples + 1] = { bytes, total } end })
table.remove(ticks, 1)()
check("子进程进度不足一秒不采样", #samples == 0)
clock = 1; table.remove(ticks, 1)()
check("子进程报告真实字节及总大小", #samples == 1 and samples[1][1] == 512 and samples[1][2] == 1024)
stop_progress(); clock = 2; exited = true; table.remove(ticks, 1)()
check("取消后不报告进度或继续轮询", #samples == 1 and #ticks == 0)

local android_spawned = 0
package.loaded["device"] = { isAndroid = function() return true end }
package.loaded["ffi/util"].runInSubProcess = function()
    android_spawned = android_spawned + 1
    return 99, 9
end
for _, kind in ipairs({ "success", "error", "cancel", "timeout", "changed" }) do
    ticks, clock, valid = {}, 0, true
    local result, calls = nil, 0
    local progress_calls = 0
    local cancel = Worker.start(function(report)
        report(3, 6)
        if kind == "error" then error("不能泄露的异常") end
        return true
    end, function(...) result = { ... }; calls = calls + 1 end,
        { deadline = 10, valid = function() return valid end,
            progress = function(bytes, total)
                check("Android sink 报告字节", bytes == 3 and total == 6)
                progress_calls = progress_calls + 1
            end })
    check("Android 不启动子进程 " .. kind, android_spawned == 0 and #ticks == 1 and calls == 0)
    if kind == "cancel" then cancel() end
    if kind == "timeout" then clock = 11 end
    if kind == "changed" then valid = false end
    local job = table.remove(ticks, 1)
    job(); job(); cancel()
    check("Android 只回调一次 " .. kind, calls == 1)
    check("Android 结果准确 " .. kind, result[1] == (kind == "success"))
    check("Android 取消超时目标变化不执行下载 " .. kind,
        progress_calls == ((kind == "success" or kind == "error") and 1 or 0))
    if kind == "error" then check("Android 异常不外泄原始消息", not result[2]:find("不能泄露", 1, true)) end
end
package.loaded["device"] = nil

local Progress = require("inkbridge_download_progress")
local label, percent = Progress.describe(1024, 2048, 512)
check("百分比和速度按字节换算", percent == 50 and label:find("512 B/s", 1, true) and label:find("1.0 KB / 2.0 KB", 1, true))
label, percent = Progress.describe(1024, nil, 0)
check("大小未知时不虚构百分比", percent == nil and label:find("大小未知", 1, true) and label:find("0 B/s", 1, true))
label, percent = Progress.describe(2048, 2048, 1048576)
check("校验前最多99且速度支持MB", percent == 99 and label:find("1.0 MB/s", 1, true))
local seconds, paints, labels, cancelled = 0, 0, {}, 0
local trap
local widget = { new = function(_, opts)
    opts.setText = function(_, text) labels[#labels + 1] = text end
    opts.setPercentage = function() end
    return opts
end }
package.loaded["socket"] = { gettime = function() return seconds end }
package.loaded["device"] = { isAndroid = function() return true end, screen = {
    getWidth = function() return 600 end, getSize = function() return {} end, scaleBySize = function(_, n) return n end } }
package.loaded["ui/font"] = { getFace = function() return {} end }
for _, name in ipairs({ "textboxwidget", "progresswidget", "verticalgroup", "trapwidget", "container/centercontainer" }) do
    package.loaded["ui/widget/" .. name] = widget
end
package.loaded["inkbridge_material"] = { card = function(group) return { group, dimen = {} } end }
package.loaded["ui/uimanager"] = { show = function(_, w) trap = w end, close = function() end,
    setDirty = function() end, forceRePaint = function() paints = paints + 1 end }
local update, close = Progress.show("测试", 2048, function() cancelled = cancelled + 1 end)
seconds = 0.5; update(512, 2048)
check("弹窗不足一秒不重绘", #labels == 0 and paints == 1)
seconds = 1; update(1024, 2048)
check("Android 传输时刷新百分比速度", #labels == 1 and labels[1]:find("50%", 1, true) and paints == 2)
trap.dismiss_callback(); seconds = 2; update(2048, 2048)
check("取消后不刷新且触发取消", cancelled == 1 and #labels == 1)
close(); trap.dismiss_callback(); seconds = 3; update(2048, 2048)
check("关闭后迟到进度无效", cancelled == 1 and #labels == 1)

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
