-- 子进程只写暂存文件；主进程负责取消、回收以及发布，绝不在UI线程执行GET。
local Worker = {}

function Worker.start(task, done, options)
    local UI = require("ui/uimanager")
    local native = require("ffi/util")
    local time = require("ui/time")
    local pid, fd = native.runInSubProcess(function(_, output)
        local safe, ok, message = pcall(task)
        -- 结果必须小于管道容量，避免父进程等待退出、子进程等待写出的死锁。
        local result = safe and ok == true and "1" or "0" .. tostring(safe and message or "下载进程执行失败。"):sub(1, 1000)
        native.writeToFD(output, result, true)
    end, true)
    if not pid then done(false, "无法启动下载进程。"); return function() end end
    local finished, stopped, poll = false
    local function stop(message)
        if finished or stopped then return end
        stopped = message or "下载已取消。"
        native.terminateSubProcess(pid)
    end
    poll = function()
        if finished then return end
        if not stopped then
            local safe, valid = pcall(options.valid)
            if time.now() >= options.deadline then stop("下载超时，未保存书籍，请重试。")
            elseif not safe or not valid then stop("书库目标已变化，已取消下载。") end
        end
        if not native.isSubProcessDone(pid) then
            -- 刚fork时进程组可能尚未建立；继续尝试终止，直到确认已回收。
            if stopped then native.terminateSubProcess(pid) end
            UI:scheduleIn(0.1, poll)
            return
        end
        finished = true
        local result = native.readAllFromFD(fd)
        if stopped then done(false, stopped)
        elseif type(result) ~= "string" or result == "" then done(false, "下载进程未返回完整结果。")
        else done(result == "1", result ~= "1" and result:sub(2) or nil) end
    end
    UI:scheduleIn(0.1, poll)
    return stop
end

return Worker
