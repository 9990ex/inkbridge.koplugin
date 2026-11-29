-- 仅用于隔离 KO_HOME 的真实运行时审查。
local U = require('ui/uimanager')
local J = require('json')
local base = '/mnt/c/Users/burn/AppData/Local/Temp/opencode/ib-skin-audit-20261129/'
IBAUDIT = {}
function IBAUDIT.ui() return require('apps/reader/readerui').instance end
function IBAUDIT.state()
    local ui = IBAUDIT.ui()
    local doc = ui.document
    return {
        night = require('device').screen.night_mode,
        configured_images = doc.configurable.nightmode_images,
        actual_images = doc._nightmode_images,
        raw_images = rawget(doc, '_nightmode_images'),
        css = ui.styletweak:getCssText(),
        page = doc:getCurrentPage(), xp = doc:getXPointer(),
    }
end
local stop
local function tick()
    local f = IBAUDIT.ui() and io.open(base .. 'request.lua', 'r')
    if f then
        local code = f:read('*a'); f:close(); os.remove(base .. 'request.lua')
        local fn, err = loadstring(code)
        local ok, result = false, err
        if fn then ok, result = xpcall(fn, debug.traceback) end
        local out = assert(io.open(base .. 'response.json', 'w'))
        out:write(J.encode({ok=ok,result=result})); out:close()
    end
    if not stop then U:scheduleIn(0.2, tick) end
end
function IBAUDIT.quit() stop = true; U:quit(); return 'quit' end
U:scheduleIn(0.5, tick)
