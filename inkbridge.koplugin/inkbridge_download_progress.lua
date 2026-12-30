-- 固定尺寸下载卡片；只有收到新采样才更新，每秒最多一次，无常驻调度回调。
local Progress = {}
local function size(bytes)
    if bytes >= 1048576 then return string.format("%.1f MB", bytes / 1048576) end
    if bytes >= 1024 then return string.format("%.1f KB", bytes / 1024) end
    return string.format("%.0f B", bytes)
end

function Progress.describe(bytes, total, speed, receiving)
    bytes = math.max(0, tonumber(bytes) or 0)
    total = tonumber(total)
    local percent = total and total > 0 and math.min(99, math.floor(bytes / total * 100)) or nil
    local amount = size(bytes) .. (total and total > 0 and (" / " .. size(total)) or "")
    local status = (receiving and "接收速度：" or "下载速度：")
        .. (speed and (size(math.max(0, speed)) .. "/s") or "计算中…")
    if receiving and percent and bytes >= total then status = "正在保存到书库…" end
    return (percent and (percent .. "%") or "大小未知") .. " · " .. amount .. "\n" .. status, percent
end

local function widgets(Screen, width, total, receiving)
    local detail = require("ui/widget/textboxwidget"):new{ text = Progress.describe(0, total, nil, receiving), width = width,
        face = require("ui/font"):getFace("cfont", 16), height = Screen:scaleBySize(70), height_adjust = false }
    local bar = require("ui/widget/progresswidget"):new{ width = width,
        height = Screen:scaleBySize(receiving and 12 or 6), radius = 0, percentage = 0 }
    return detail, bar
end

-- 接收沿用确认框的取消按钮。由原有进程回收回调传入最新采样，不单独调度。
function Progress.receiver(total)
    local screen = require("device").screen
    local time = require("ui/time")
    local width = math.floor(math.min(screen:getWidth(), screen:getHeight()) * 2/3)
    local detail, bar = widgets(screen, width, total, true)
    local last, received = time.boottime_or_monotonic(), 0
    return { detail, bar }, function(bytes)
        if not bytes or bytes <= received or bytes > total then return end
        local now = time.boottime_or_monotonic()
        if now - last < time.s(1) then return end
        local label, percent = Progress.describe(bytes, total, (bytes - received) / time.to_s(now - last), true)
        detail:setText(label)
        bar:setPercentage(percent / 100)
        last, received = now, bytes
        return true
    end
end

function Progress.show(title, total, cancel)
    local UI = require("ui/uimanager")
    local Device = require("device")
    local Screen = Device.screen
    local clock = require("socket").gettime
    local width = math.floor(Screen:getWidth() * 0.72)
    local Text = require("ui/widget/textboxwidget")
    local Font = require("ui/font")
    local detail, bar = widgets(Screen, width, total, false)
    local group = require("ui/widget/verticalgroup"):new{ align = "left",
        Text:new{ text = "正在下载《" .. title .. "》", width = width, face = Font:getFace("cfont", 20) },
        detail, bar,
        Text:new{ text = "点击取消下载", width = width, face = Font:getFace("cfont", 14) },
    }
    local trap = require("ui/widget/trapwidget"):new{ text = nil }
    trap.invisible = false
    trap.frame = require("inkbridge_material").card(group, { outline = true })
    trap[1] = require("ui/widget/container/centercontainer"):new{ dimen = Screen:getSize(), trap.frame }
    local stopped, last_time, last_bytes = false, clock(), 0
    trap.dismiss_callback = function()
        if stopped then return end
        stopped = true
        cancel()
    end
    UI:show(trap)
    UI:forceRePaint()
    return function(bytes, expected)
        if stopped then return end
        local now = clock()
        if now - last_time < 1 then return end
        bytes = math.max(last_bytes, tonumber(bytes) or 0)
        local label, percent = Progress.describe(bytes, expected or total, (bytes - last_bytes) / (now - last_time))
        detail:setText(label)
        bar:setPercentage((percent or 0) / 100)
        last_time, last_bytes = now, bytes
        UI:setDirty(trap, "ui", trap.frame.dimen)
        -- Android 的同步 GET 不返回事件循环，局部脏区需在 sink 中主动绘制。
        if Device.isAndroid and Device:isAndroid() then UI:forceRePaint() end
    end, function()
        stopped = true
        trap.dismiss_callback = function() end
        UI:close(trap)
    end
end

return Progress
