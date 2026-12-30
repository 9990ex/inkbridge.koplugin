-- 仅在支持 fork 的宿主处理阻塞调用。子进程返回有界数据，界面更新留在父进程。
local Background = {}
local Life = require("inkbridge_lifecycle")
local running, count = {}, 0
local MAX = 2 * 1024 * 1024

function Background.supported(plugin)
    if not plugin or not plugin._background_history or not require("ui/uimanager").scheduleIn then return false end
    local device = require("device")
    return not device:isAndroid()
end

function Background.stop()
    for _,cancel in pairs(running) do pcall(cancel,"操作已取消。") end
end

function Background.run(plugin, work, callback, valid, timeout, late_cleanup)
    local time = require("ui/time")
    local json = require("rapidjson")
    local worker = require("inkbridge_download_worker")
    if count >= 3 then callback(false,"后台任务繁忙，请稍后重试。","not_started") return end
    local epoch, guard = Life.epoch, valid or plugin._target_valid
    valid = function() return Life.active(epoch) and (not guard or guard()) end
    if not valid() then callback(false,"操作目标已变化。","not_started") return end
    local path = plugin:_download_staging_path()
    local function task()
        -- 显式命名，保留中间为 nil 的返回值（例如第三项错误为空，第四项为 ETag）。
        local a,b,c,d = work()
        local data = json.encode({a=a,b=b,c=c,d=d})
        if #data > MAX then return false,"返回内容过大，请缩小目录范围。" end
        local f = io.open(path,"wb")
        if not f then return false,"无法创建结果文件。" end
        local written = f:write(data)
        local closed = f:close()
        return not not (written and closed),"写入结果文件失败。"
    end
    local finished = false
    local function done(ok,message,deferred,status)
        if finished then return end
        finished, running[path], count = true, nil, count-1
        if deferred then callback(false,message,nil,nil,nil,true); return end
        local f = ok and io.open(path,"rb")
        local data = f and f:read(MAX+1)
        if f then f:close() end
        os.remove(path)
        if not Life.active(epoch) then callback(false,"操作已取消。"); return end
        if not ok then callback(false,message,status); return end
        local read, result = pcall(json.decode,data or "")
        if not read or type(result) ~= "table" then callback(false,"后台结果不完整。") return end
        callback(true,result.a,result.b,result.c,result.d)
    end
    local options = {
        valid=valid,deadline=time.now()+time.s(timeout or 15),
        timeout_message="后台请求超时，请重试。",
        on_reaped=function() os.remove(path); if late_cleanup then late_cleanup() end end,
    }
    count = count+1
    local safe,cancel = pcall(worker.start,task,done,options)
    if not safe then
        if options.spawned then done(false,"后台进程状态未知。")
        else done(false,"无法启动后台任务。",nil,"not_started") end
    elseif not finished then running[path]=cancel end
end

return Background
