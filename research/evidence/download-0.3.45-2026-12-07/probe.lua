-- 隔离KOReader运行探针，调用真实下载和书库控件，不连接用户云端。
package.path = os.getenv("IB_PLUGIN_DIR") .. "/?.lua;" .. package.path
local UI = require("ui/uimanager")
local Download = require("inkbridge_library_download")
local Library = require("inkbridge_library")
local Home = require("inkbridge_home")
local json = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local Probe = require("ui/widget/container/widgetcontainer"):extend{ name = "downloadprobe" }
function Probe:init()
    if not self.ui.document then return end
    local root, base = os.getenv("KO_HOME"), os.getenv("IB_LAB_URL")
    local data = { checks = {}, version = dofile(os.getenv("IB_PLUGIN_DIR") .. "/_meta.lua").version }
    -- 探针可能先于墨桥初始化；真正测试延迟到下一轮UI调度。
    local plugin = self.ui
    local server = { type = "webdav", address = base, url = "books", username = "lab", password = "lab" }
    local client
    local folder = root .. "/books"
    assert(lfs.mkdir(folder))
    G_reader_settings:saveSetting(Library.LOCAL_KEY, folder)
    local function save()
        local f = assert(io.open(root .. "/evidence.json", "wb")); f:write(json.encode(data)); f:close()
    end
    local function safe(fn)
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then data.error = tostring(err); save(); UI:quit() end
    end
    local function later(fn) UI:scheduleIn(0.2, function() safe(fn) end) end
    local function check(name, value)
        assert(value, name); data.checks[#data.checks + 1] = name; save()
    end
    local function book(name, size)
        return { title = name, remote = { path = "books/" .. name, title = name, item = { filesize = size } },
            local_records = {}, cloud_records = {} }
    end
    local function read(path)
        local f = assert(io.open(path, "rb")); local value = f:read("*a"); f:close(); return value
    end
    local good, oversize, slow = book("正常书籍.txt", 12), book("oversize.txt", 3), book("slow.txt", 200000)
    local function finish()
        check("所有失败均清理独占暂存目录", (function()
            for name in lfs.dir(folder) do if name:find(".inkbridge-download-", 1, true) then return false end end
            return true
        end)())
        local books = Library.catalog({}, {}, {}, function(path) return lfs.attributes(path, "mode") == "file" end,
            require("inkbridge_state").book_id, { good.remote, oversize.remote }, Download.bindings(server, { good.remote, oversize.remote }))
        -- 清除首次运行提示，截图只记录被验证的书库，不让通知遮挡条目。
        while #UI._window_stack > 1 do UI:close(UI._window_stack[#UI._window_stack].widget) end
        -- 独立文件管理器上下文呈现真实控件，避免阅读器onHome重定向到首页。
        Home.show({ ui = {} }, "library", 1, { source = "webdav", root = "books", books = books, book_server = server })
        later(function()
            check("真实书库呈现下载与未下载条目", #Home.instance.library_rows == 2 and #Home.instance.book_download == 1)
            require("device").screen.bb:writePNG(root .. "/library.png")
            Home.instance:leave()
            -- 正常退出后由Python再次读取配置，验证来源绑定持久化。
            G_reader_settings:flush()
            save(); UI:quit()
        end)
    end
    local function cancellation()
        local heartbeat, cancel = false
        cancel = Download.start(client, slow, folder, function(ok, message)
            later(function()
                check("真实慢速GET期间UI继续调度", heartbeat)
                check("真实子进程取消不发布文件并释放锁", not ok and message:find("取消", 1, true)
                    and not lfs.attributes(folder .. "/slow.txt") and not Download.running)
                finish()
            end)
        end)
        UI:scheduleIn(0.35, function() heartbeat = true; cancel() end)
    end
    later(function()
        plugin = assert(self.ui.inkbridge)
        client = Library.client(plugin, server)
        Download.start(client, good, folder, function(ok, message)
            later(function()
                check("真实子进程GET原子发布正确内容", ok and read(good.file) == "hello world\n" and not Download.running)
                check("真实下载来源绑定可回读", Download.bindings(server, { good.remote })[good.remote.path] == good.file)
                Download.start(client, oversize, folder, function(over_ok, over_message)
                    later(function()
                        check("真实超额HTTP响应被拒绝且不发布", not over_ok and over_message:find("超过书目大小", 1, true)
                            and not lfs.attributes(folder .. "/oversize.txt") and not Download.running)
                        cancellation()
                    end)
                end)
            end)
        end)
    end)
end
return Probe
