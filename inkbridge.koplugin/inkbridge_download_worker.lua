-- 非 Android 使用子进程；Android 在可恢复的 Lua 调用栈内分块收书。
local Worker = {}
local pending = {}

-- KPW3 的旧内核没有 MemAvailable，沿用本地书库的空闲页 + 非活动文件页估计。
local function low_memory(limit_mib)
    local f = io.open("/proc/meminfo", "r")
    if not f then return false end
    local text = f:read(2048) or ""
    f:close()
    local kib = tonumber(text:match("MemAvailable:%s*(%d+)"))
    if not kib then
        local free = tonumber(text:match("MemFree:%s*(%d+)"))
        local inactive = tonumber(text:match("Inactive%(file%):%s*(%d+)"))
        if free and inactive then kib = free + inactive end
    end
    return kib and kib < limit_mib * 1024
end

-- 超过回收期限不再唤醒设备。后续用户操作只检查一次，确认退出才处理暂存。
function Worker.collect()
    local native = require("ffi/util")
    for pid, item in pairs(pending) do
        if native.isSubProcessDone(pid) then
            pending[pid] = nil
            pcall(native.readAllFromFD,item.fd)
            if item.cleanup then pcall(item.cleanup) end
        end
    end
    return next(pending) == nil
end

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
        local slice = time.now()
        local function pause(force)
            if stopped or time.now() >= options.deadline then return false end
            if force or time.now() - slice >= time.s(0.025) then return coroutine.yield() end
            return not stopped and time.now() < options.deadline
        end
        local thread = coroutine.create(function()
            return task(function(bytes, total)
                if not finished and not stopped and options.progress then options.progress(bytes, total) end
            end,pause)
        end)
        local started = false
        local function step()
            if finished then return end
            if not stopped then
                local safe_v, valid = pcall(options.valid)
                if time.now() >= options.deadline then stopped = "下载超时，未保存书籍，请重试。"
                elseif not safe_v or not valid then stopped = "书库目标已变化，已取消下载。" end
            end
            if stopped and not started then
                finished = true
                done(false, stopped)
                return
            end
            started, slice = true, time.now()
            local safe, ok, message = coroutine.resume(thread, not stopped)
            if safe and coroutine.status(thread) == "suspended" then
                UI:scheduleIn(0.015, step)
                return
            end
            finished = true
            if stopped then done(false, stopped)
            elseif safe and ok == true then done(true, nil)
            else done(false, tostring(safe and message or "下载进程执行失败。"):sub(1, 1000)) end
        end
        UI:scheduleIn(0, step)
        return stop
    end
    if not Worker.collect() then
        done(false,"上次进程尚未退出，请稍后重试。",nil,"not_started")
        return function() end
    end
    if low_memory(45) then
        done(false,"可用内存不足，请稍后重试。",nil,"not_started")
        return function() end
    end
    local pid, fd = native.runInSubProcess(function(_, output)
        local safe, ok, message = pcall(task)
        -- 结果必须小于管道容量，避免父进程等待退出、子进程等待写出的死锁。
        local result = safe and ok == true and "1" or "0" .. tostring(safe and message or "下载进程执行失败。"):sub(1, 1000)
        native.writeToFD(output, result, true)
    end, true)
    if not pid then done(false, "无法启动后台进程。",nil,"not_started"); return function() end end
    options.spawned = true
    local finished, stopped, poll = false
    local stop_attempts, poll_delay, reap_deadline = 0, 0.1
    local last_progress = time.now()
    local next_memory_check = last_progress + time.s(1)
    local function stop(message)
        if finished or stopped then return end
        stopped = message or "下载已取消。"
        reap_deadline = time.now() + time.s(15)
        native.terminateSubProcess(pid)
    end
    poll = function()
        if finished then return end
        if not stopped then
            local safe, valid = pcall(options.valid)
            if time.now() >= options.deadline then stop(options.timeout_message or "下载超时，未保存书籍，请重试。")
            elseif not safe or not valid then stop("书库目标已变化，已取消下载。")
            elseif time.now() >= next_memory_check then
                next_memory_check = time.now() + time.s(1)
                if low_memory(28) then stop("可用内存不足，已停止后台任务。") end
            end
        end
        if not native.isSubProcessDone(pid) then
            if not stopped and options.progress and options.stage_path and time.now() - last_progress >= time.s(1) then
                last_progress = time.now()
                local sampled, bytes = pcall(require("libs/libkoreader-lfs").attributes, options.stage_path, "size")
                if sampled then pcall(options.progress, bytes or 0, options.total_bytes) end
            end
            -- 刚 fork 时进程组可能尚未建立。限制补发次数，回收前不能清理正在写入的文件。
            if stopped then
                if time.now() >= reap_deadline then
                    finished = true
                    pending[pid] = { fd=fd, cleanup=options.on_reaped }
                    done(false,"进程尚未退出，已停止轮询。请稍后重试。",true)
                    return
                end
                if stop_attempts < 5 then
                    stop_attempts = stop_attempts + 1
                    native.terminateSubProcess(pid)
                end
                poll_delay = math.min(5, poll_delay * 2)
                poll_delay = math.min(poll_delay, math.max(0.05,(reap_deadline-time.now())/time.s(1)))
            end
            UI:scheduleIn(poll_delay, poll)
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
