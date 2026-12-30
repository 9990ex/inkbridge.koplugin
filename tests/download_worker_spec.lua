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
    if kind=="spawn" then check("创建失败标记为未派发",result[4]=="not_started") end
    if kind == "cancel" or kind == "timeout" or kind == "changed" then
        check("取消超时目标变化终止进程 " .. kind, killed > 0)
    end
    if kind == "error" then check("异常不外泄原始消息", not result[2]:find("不能泄露", 1, true)) end
end

do
    local background = require("inkbridge_background")
    local old_json=package.loaded.rapidjson
    package.loaded.rapidjson={}
    local n,results=0,{}
    local client={_download_staging_path=function() n=n+1;return "ib-test-unused-"..n..".tmp" end}
    local function run()
        background.run(client,function()error("不应执行")end,function(...)results[#results+1]={...}end)
    end
    ticks,clock,exited,killed,spawned={},0,false,0,true
    run();run();run();run()
    check("后台只派发三个任务，第四个标记未发送",n==3 and #ticks==3 and #results==1 and results[1][3]=="not_started")
    clock,exited=16,true
    for i=1,3 do table.remove(ticks,1)() end
    check("进度请求超时不用整书文案",#results==4 and results[2][2]=="后台请求超时，请重试。" and not results[2][3])
    spawned=false;run()
    check("后台派发失败保留未发出状态",#results==5 and results[5][3]=="not_started" and #ticks==0)
    local start=Worker.start
    Worker.start=function() error("spawn failure") end
    run();check("启动前异常属于未发出",results[6][3]=="not_started")
    Worker.start=function(_,_,options) options.spawned=true; error("after spawn") end
    run();check("已创建进程后异常不能声称未发出",not results[7][1] and not results[7][3])
    Worker.start=start
    package.loaded.rapidjson=old_json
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

ticks, clock, exited, killed, spawned = {}, 0, false, 0, true
local reaped = 0
local stop = Worker.start(function() return true end, function() reaped=reaped+1 end,
    {deadline=10,valid=function() return true end})
stop()
for i=1,20 do table.remove(ticks,1)() end
check("取消等待回收时限制终止次数", killed==6 and #ticks==1 and reaped==0)
exited=true; table.remove(ticks,1)()
check("迟延退出后结束轮询", #ticks==0 and reaped==1)
ticks, clock, exited, killed = {}, 0, false, 0
local detached, cleaned = 0, 0
local cancel_late = Worker.start(function() return true end,function(ok,_,late)
    if not ok and late then detached=detached+1 end
end,{deadline=10,valid=function()return true end,on_reaped=function()cleaned=cleaned+1 end})
cancel_late(); clock=60; table.remove(ticks,1)()
check("迟迟不退时停止后台轮询，保留暂存",detached==1 and #ticks==0 and cleaned==0)
exited=true
if Worker.collect then Worker.collect(); Worker.collect() end
check("下次操作确认退出后仅清理一次",cleaned==1)
do
    local open, mem = io.open, "MemFree: 16000 kB\nInactive(file): 30079 kB\n"
    io.open = function(path, ...)
        if path ~= "/proc/meminfo" then return open(path, ...) end
        return { read=function() return mem end, close=function() end }
    end
    local function start()
        ticks, clock, exited, killed, child = {}, 0, false, 0, nil
        local result
        Worker.start(function() return true end,function(...) result={...} end,
            {deadline=10,valid=function()return true end})
        return result
    end
    local denied=start()
    check("低内存拒绝明确为未派发",denied and denied[4]=="not_started")
    check("旧内核不足45 MiB不创建子进程",denied and not denied[1] and denied[2]:find("内存不足") and not child and #ticks==0)
    mem="MemAvailable: 46079 kB\nMemFree: 90000 kB\nInactive(file): 100000 kB"
    check("新内核优先采用MemAvailable",start() and not child)
    mem="MemFree: 16000 kB\nInactive(file): 30080 kB"
    check("旧内核等于45 MiB允许启动",not start() and child and #ticks==1)
    mem="MemFree: 16000 kB\nInactive(file): 12672 kB"
    clock=1; table.remove(ticks,1)()
    check("等于28 MiB不误停",killed==0)
    mem="MemFree: 16000 kB\nInactive(file): 12671 kB"
    clock=2; exited=true; table.remove(ticks,1)()
    check("旧内核运行中低于28 MiB终止并回收",killed==1 and #ticks==0)
    io.open=open
end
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
ticks,clock={},0
local outcome,steps=nil,0
local halt=Worker.start(function(_,pause)
    steps=steps+1
    if pause(true) then steps=steps+1 end
    return true
end,function(ok) outcome=ok end,{deadline=10,valid=function()return true end})
table.remove(ticks,1)()
check("安卓分块后能处理界面输入",#ticks==1 and outcome==nil)
halt(); if ticks[1] then table.remove(ticks,1)() end
check("安卓取消后不再读下一块",outcome==false and steps==1 and #ticks==0)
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
    opts.setPercentage = function(self, value) self.percentage = value end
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

local time = require("ui/time")
time.boottime_or_monotonic = function() return seconds end
time.to_s = function(n) return n end
require("device").screen.getHeight = function() return 800 end
local widgets, sample = Progress.receiver(2048)
check("接收起始显示大小与零进度", widgets[1].text:find("0% · 0 B / 2.0 KB",1,true) and widgets[2].percentage==0)
seconds = 3.8
check("接收不足一秒不重绘", not sample(512) and #labels==1)
seconds = 4
check("接收按最近字节数显示进度条和速度", sample(1024) and widgets[2].percentage==0.5
    and labels[2]:find("接收速度：1.0 KB/s",1,true))
seconds = 5
check("重复、回退及超额采样不重绘", not sample(1024) and not sample(10) and not sample(2049) and #labels==2)
check("收齐暂存文件后仍等待保存", sample(2048) and widgets[2].percentage==0.99 and labels[3]:find("正在保存",1,true))
local next_widgets = Progress.receiver(4096)
check("连续收书重置进度", next_widgets[2].percentage==0 and next_widgets[1].text:find("4.0 KB",1,true))

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
