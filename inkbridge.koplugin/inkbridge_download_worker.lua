-- 非 Android 使用子进程；Android 延后在主线程下载，由 sink 报告进度。
local Worker = {}

function Worker.start(task, done, options)
    local UI = require("ui/uimanager")
    local native = require("ffi/util")
    local time = require("ui/time")
    local ok_d, Device = pcall(require, "device")
    if ok_d and type(Device) == "table" and Device.isAndroid and Device:isAndroid() then
        local finished, stopped = false, nil
        local function stop(message)
            if finished or stopped then return end
            stopped = message or "下载已取消。"
        end
        UI:scheduleIn(0, function()
            if finished then return end
            if not stopped then
                local safe_v, valid = pcall(options.valid)
                if time.now() >= options.deadline then stopped = "下载超时，未保存书籍，请重试。"
                elseif not safe_v or not valid then stopped = "书库目标已变化，已取消下载。" end
            end
            if stopped then
                finished = true
                done(false, stopped)
                return
            end
            local safe, ok, message = pcall(task, function(bytes, total)
                if not finished and not stopped and options.progress then options.progress(bytes, total) end
            end)
            finished = true
            if stopped then done(false, stopped)
            elseif safe and ok == true then done(true, nil)
            else done(false, tostring(safe and message or "下载进程执行失败。"):sub(1, 1000)) end
        end)
        return stop
    end
    local pid, fd = native.runInSubProcess(function(_, output)
        local safe, ok, message = pcall(task)
        -- 结果必须小于管道容量，避免父进程等待退出、子进程等待写出的死锁。
        local result = safe and ok == true and "1" or "0" .. tostring(safe and message or "下载进程执行失败。"):sub(1, 1000)
        native.writeToFD(output, result, true)
    end, true)
    if not pid then done(false, "无法启动下载进程。"); return function() end end
    local finished, stopped, poll = false
    local last_progress = time.now()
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
            if not stopped and options.progress and options.stage_path and time.now() - last_progress >= time.s(1) then
                last_progress = time.now()
                local bytes = require("libs/libkoreader-lfs").attributes(options.stage_path, "size")
                options.progress(bytes or 0, options.total_bytes)
            end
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
