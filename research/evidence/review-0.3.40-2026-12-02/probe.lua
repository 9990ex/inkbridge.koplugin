-- 隔离真实 KOReader 运行验证；只连接本脚本创建的回环 HTTP 服务。
package.path = os.getenv("IB_PLUGIN_DIR") .. "/?.lua;" .. package.path
local UI = require("ui/uimanager")
local State = require("inkbridge_state")
local WebDAV = require("inkbridge_webdav")
local Sync = require("inkbridge_home_sync")
local json = require("rapidjson")
local Probe = require("ui/widget/container/widgetcontainer"):extend{ name = "reviewprobe" }

function Probe:init()
    if not self.ui.document then return end
    local reader, root = self.ui, os.getenv("KO_HOME")
    local evidence = { checks = {} }
    local plugin = assert(reader.inkbridge)
    local base = assert(os.getenv("IB_LAB_URL"))
    assert(base:match("^http://127%.0%.0%.1:%d+$"))
    local function save()
        local f = assert(io.open(root .. "/evidence.json", "wb"))
        f:write(json.encode(evidence)); f:close()
    end
    local function guard(fn)
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then evidence.error = tostring(err); save(); UI:quit() end
    end
    local function later(fn)
        UI:scheduleIn(0.25, function() guard(fn) end)
    end
    local function check(name, value)
        assert(value, name)
        evidence.checks[#evidence.checks + 1] = name
        save()
    end
    local function target(group)
        plugin.server = { type = "webdav", name = "Isolated lab", address = base,
            username = "lab", password = "lab", url = group }
    end
    local function fixture(group, entry)
        local http, ltn12 = require("socket.http"), require("ltn12")
        local body = json.encode(State.to_payload(entry))
        local _, code = http.request{ url = base .. "/__fixture/" .. group, method = "POST",
            headers = { ["content-length"] = #body }, source = ltn12.source.string(body),
            sink = ltn12.sink.null(), redirect = false }
        assert(code == 204, tostring(code))
        target(group)
    end
    local function clear_dialogs()
        while #UI._window_stack > 1 do UI:close(UI._window_stack[#UI._window_stack].widget) end
    end
    local entry, original
    local function jump_checks()
        clear_dialogs()
        original = State.read_position(reader)
        reader:handleEvent(require("ui/event"):new("GotoPage", 3))
        later(function()
            entry = assert(plugin:_book_context())
            check("真实TXT可采集完整身份和xpointer", #entry.book_id == 32 and entry.xpointer ~= original.xpointer)
            reader:handleEvent(require("ui/event"):new("GotoXPointer", original.xpointer, original.xpointer))
            later(function()
                WebDAV.confirm_jump(plugin, entry)
                later(function()
                    local dialog = UI._window_stack[#UI._window_stack].widget
                    check("真实跳转确认框可见", type(dialog.ok_callback) == "function")
                    require("device").screen.bb:writePNG(root .. "/jump-confirm.png")
                    dialog.ok_callback(); UI:close(dialog)
                    later(function()
                        check("身份相符确认后真实位置改变", plugin:_book_context().xpointer ~= original.xpointer)
                        fixture("safe", entry)
                        Sync.delete_book_remote(plugin, { file = reader.document.file, book_id = entry.book_id },
                            function(ok, message) later(function()
                                evidence.safe = message
                                check("真实provider强ETag整书删除完成", ok and not Sync.deleting)
                                fixture("weak", entry)
                                Sync.delete_book_remote(plugin, { file = reader.document.file, book_id = entry.book_id },
                                    function(weak_ok, weak_message) later(function()
                                        evidence.weak = weak_message
                                        check("真实弱ETag整批拒绝删除", not weak_ok and weak_message:find("强 ETag", 1, true))
                                        fixture("race", entry)
                                        Sync.delete_book_remote(plugin, { file = reader.document.file, book_id = entry.book_id },
                                            function(race_ok, race_message) later(function()
                                                evidence.race = race_message
                                                check("真实HTTP412删除失败并释放锁", not race_ok and not Sync.deleting)
                                                fixture("prune", entry)
                                                plugin:_prune_history(entry.book_id, "not-present", function(count) later(function()
                                                    check("真实自动清理五条只删除两条", count == 2)
                                                    clear_dialogs()
                                                    WebDAV.confirm_jump(plugin, entry)
                                                    later(function()
                                                        local stale = UI._window_stack[#UI._window_stack].widget
                                                        local callback = assert(stale.ok_callback)
                                                        UI:close(stale)
                                                        -- 此处只验证关闭后的迟到回调，禁止额外上传以便断言云端访问全是测试用例发起。
                                                        plugin.server = nil
                                                        reader:onClose()
                                                        check("真实关书后document已释放", reader.document == nil)
                                                        callback()
                                                        later(function()
                                                            require("device").screen.bb:writePNG(root .. "/closed-guard.png")
                                                            check("真实关书后旧确认回调安全返回", reader.document == nil)
                                                            evidence.version = require("_meta").version
                                                            save(); UI:quit()
                                                        end)
                                                    end)
                                                end) end)
                                            end) end)
                                    end) end)
                            end) end)
                    end)
                end)
            end)
        end)
    end
    UI:scheduleIn(2, function() guard(jump_checks) end)
end

return Probe
