-- 文件管理器和阅读器共享。仅管理前台业务；看板唤醒和进程回收有独立的退出条件。
local Life = { epoch = 0, suspended = false, exiting = false }
local cancellations = {}

function Life.active(epoch)
    return not Life.suspended and not Life.exiting and (epoch == nil or epoch == Life.epoch)
end

-- 任务正常结束时必须解除登记，避免持有已关闭的文档和页面。
function Life.watch(cancel)
    cancellations[cancel] = true
end

function Life.forget(cancel)
    cancellations[cancel] = nil
end

function Life.invalidate()
    Life.epoch = Life.epoch + 1
    local old = cancellations
    cancellations = {}
    for cancel in pairs(old) do
        local ok, err = pcall(cancel)
        if not ok then require("logger").warn("墨桥：取消任务失败", err) end
    end
end

function Life.nextTick(ui, action)
    local epoch = Life.epoch
    if not Life.active(epoch) then return end
    local run
    local function cancel() ui:unschedule(run) end
    run = function()
        Life.forget(cancel)
        if Life.active(epoch) then action() end
    end
    Life.watch(cancel)
    ui:nextTick(run)
end

return Life
