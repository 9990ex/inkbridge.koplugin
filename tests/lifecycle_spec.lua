package.path = "inkbridge.koplugin/?.lua;" .. package.path
local Life = require("inkbridge_lifecycle")
local n, queue, done = 0, {}, 0
local function check(result, message)
    assert(result, message)
    n = n + 1
end
local ui = {
    nextTick = function(_, fn) queue[fn] = true end,
    unschedule = function(_, fn) queue[fn] = nil end,
}
local function work() done = done + 1 end
for _ = 1, 100 do
    local epoch = Life.epoch
    Life.nextTick(ui, work)
    local stale = assert(next(queue))
    Life.suspended = true
    Life.invalidate()
    Life.nextTick(ui, work)
    check(not next(queue) and not Life.active(), "休眠没有残留业务任务")
    Life.suspended = false
    stale()
    check(not Life.active(epoch) and done == 0, "恢复不重放旧回调")
end
Life.nextTick(ui, work)
local fn = next(queue)
queue[fn] = nil
fn()
local cancelled = 0
local function stop() cancelled = cancelled + 1 end
Life.watch(stop); Life.forget(stop); Life.invalidate()
check(done == 1 and cancelled == 0, "正常完成后不再重复取消")
Life.watch(stop); Life.exiting = true; Life.invalidate(); Life.invalidate()
Life.nextTick(ui, work)
check(cancelled == 1 and not next(queue), "退出幂等且拒绝重新派工")
print(string.format("合计：%d 通过，0 失败", n))
