-- 子进程监控、取消与超时：模拟原生进程接口，避免实际fork。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end
local ticks, clock, exited, reply, killed, child, valid, spawned
package.loaded["ui/uimanager"] = { scheduleIn = function(_, _, fn) ticks[#ticks + 1] = fn end }
package.loaded["ui/time"] = { now = function() return clock end }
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
print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
