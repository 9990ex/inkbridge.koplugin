-- 文件替换统一测试；用内存文件系统注入磁盘故障，不操作用户文件。
package.path = "inkbridge.koplugin/?.lua;" .. package.path
local passed, failed = 0, 0
local function check(name, value)
    if value then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end

local FileIO = require("inkbridge_fileio")
local original_open, original_rename, original_remove, original_jit = io.open, os.rename, os.remove, jit
local scenarios = { "open", "write", "close", "rename", "backup", "replace", "rollback",
    "backup_exists", "posix", "success_windows" }

for _, suffix in ipairs({ ".tmp", ".part" }) do
    for _, failure in ipairs(scenarios) do
        local path, tmp = "fileio-spec", "fileio-spec" .. suffix
        local backup = tmp .. ".old"
        local files, renames, closes = { [path] = "old" }, 0, 0
        local windows = failure ~= "posix"
        if failure == "backup_exists" then files[backup] = "recovery" end
        jit = { os = windows and "Windows" or "Linux" }

        io.open = function(file, mode)
            assert(file == tmp and mode == "wb")
            if failure == "open" then return nil, "open failed" end
            files[file] = ""
            return {
                write = function(_, text)
                    if failure == "write" then return nil, "write failed" end
                    files[file] = text
                    return true
                end,
                close = function()
                    closes = closes + 1
                    if failure == "close" then return nil, "close failed" end
                    return true
                end,
            }
        end
        os.rename = function(from, to)
            renames = renames + 1
            if from == tmp and to == path and failure == "rename" then
                return nil, "rename failed", 13
            end
            if from == tmp and to == path and files[path] and windows then
                return nil, "target exists", 17
            end
            if from == path and to == backup and failure == "backup" then
                return nil, "backup failed", 13
            end
            if from == path and to == backup and files[backup] then
                return nil, "backup already exists", 17
            end
            if from == tmp and to == path and (failure == "replace" or failure == "rollback") then
                return nil, "replace failed", 13
            end
            if from == backup and to == path and failure == "rollback" then
                return nil, "restore failed", 13
            end
            if files[to] and not (jit.os == "Linux" and from == tmp and to == path) then
                return nil, "target exists", 17
            end
            files[to], files[from] = files[from], nil
            return true
        end
        os.remove = function(file)
            assert(file ~= path, "不能删除原目标")
            files[file] = nil
            return true
        end

        local ok, err = FileIO.write(path, "new", suffix)
        local label = suffix .. " " .. failure
        if failure == "success_windows" or failure == "posix" then
            check("成功替换目标 " .. label, ok and files[path] == "new")
            check("成功清理临时文件和备份 " .. label, not files[tmp] and not files[backup])
        elseif failure == "rollback" then
            check("回滚失败仍保留原文件备份 " .. label, not ok and files[backup] == "old")
            check("回滚失败报告备份路径 " .. label, type(err) == "string" and err:find(backup, 1, true))
        else
            check("失败时保留原目标 " .. label, not ok and files[path] == "old")
            check("失败时清理临时文件 " .. label, not files[tmp])
            if failure == "backup_exists" then check("不覆盖旧恢复文件 " .. label, files[backup] == "recovery") end
        end
        if failure == "write" or failure == "close" then
            check("写入未完成不替换且关闭句柄 " .. label, renames == 0 and closes == 1)
        elseif failure == "rename" then
            check("非替换错误不擅自挪动目标 " .. label, renames == 1)
        end
    end
end

io.open, os.rename, os.remove, jit = original_open, original_rename, original_remove, original_jit
local path = "fileio-real-spec"
check("首次真实写入", FileIO.write(path, "first"))
check("重复真实覆盖", FileIO.write(path, "second"))
local file = assert(io.open(path, "rb"))
check("真实回读为新内容", file:read("*a") == "second")
file:close()
os.remove(path)

-- 模拟 Android 共享存储：renameat2/硬链接不可用，独占复制不覆盖且失败清理。
local real_ffi = require("ffi")
for _, kind in ipairs({ "success", "short", "exists", "open", "read", "write", "zero", "close", "source_close", "cleanup", "link_exists", "link_eacces", "atomic" }) do
    local files = { stage = string.rep("abc", 50000) }
    local opened, writes, removed_target, read_size, position, errno = 0, 0, false, 0, 1, 95
    if kind == "exists" or kind == "link_exists" then files.target = "原文件" end
    package.loaded["ffi"] = {
        cdef = function() end, cast = real_ffi.cast, errno = function() return errno end,
        C = {
            syscall = function()
                if kind == "atomic" then files.target, files.stage = files.stage, nil; return 0 end
                errno = 95; return -1
            end,
            link = function() errno = kind == "link_exists" and 17 or kind == "link_eacces" and 13 or 1; return -1 end,
            open = function(_, flags, mode)
                check("独占创建且权限0600 " .. kind, flags == 193 and tonumber(mode) == 384)
                opened = opened + 1
                if files.target or kind == "open" then errno = files.target and 17 or 13; return -1 end
                files.target = ""; return 9
            end,
            write = function(_, pointer, count)
                writes = writes + 1
                if kind == "write" or kind == "cleanup" then return -1 end
                if kind == "zero" then return 0 end
                local n = kind == "short" and math.min(4096, count) or count
                files.target = files.target .. real_ffi.string(pointer, n)
                return n
            end,
            close = function() return kind == "close" and -1 or 0 end,
        },
    }
    io.open = function(_, mode)
        assert(mode == "rb")
        return { read = function(_, n)
            read_size = math.max(read_size, n)
            if kind == "read" then return nil, "read error" end
            if position > #files.stage then return nil end
            local chunk = files.stage:sub(position, position + n - 1)
            position = position + #chunk
            return chunk
        end, close = function() return kind ~= "source_close" end }
    end
    os.remove = function(name)
        if name == "target" then removed_target = true end
        if kind == "cleanup" and name == "target" then return nil end
        files[name] = nil; return true
    end
    local ok, err = FileIO.publish_new("stage", "target")
    if kind == "success" or kind == "short" or kind == "atomic" or kind == "link_eacces" then
        check("发布完整内容 " .. kind, ok and files.target == string.rep("abc", 50000) and not files.stage)
        if kind ~= "atomic" then check("复制使用64KB上限 " .. kind, read_size == 65536) end
    elseif kind == "exists" or kind == "link_exists" then
        check("已有目标不覆盖或删除 " .. kind, not ok and files.target == "原文件" and not removed_target and writes == 0)
    elseif kind == "open" then
        check("创建失败不删其他文件", not ok and not removed_target and writes == 0)
    elseif kind == "cleanup" then
        check("清理失败明确报告路径", not ok and files.stage and err:find("target", 1, true))
    else
        check("失败删除本次半成品并保留暂存 " .. kind, not ok and not files.target and files.stage and removed_target)
    end
end
package.loaded["ffi"] = real_ffi
io.open, os.rename, os.remove, jit = original_open, original_rename, original_remove, original_jit

-- 强制走兼容分支，但使用真实 libc 验证可变参数、权限与短块复制。
local source_path, target_path = "fileio-copy-source-spec", "fileio-copy-target-spec"
local payload = string.rep("copy", 40000)
assert(FileIO.write(source_path, payload))
package.loaded["ffi"] = { cdef = real_ffi.cdef, cast = real_ffi.cast,
    errno = function() return 95 end,
    C = setmetatable({ syscall = function() return -1 end, link = function() return -1 end },
        { __index = real_ffi.C }) }
local chunks = 0
check("取消独占复制不发布", not FileIO.publish_new(source_path, target_path, function()
    chunks = chunks+1; return chunks==1
end))
check("取消后删除部分目标文件", chunks==2 and not io.open(target_path, "rb"))
check("真实独占复制成功", FileIO.publish_new(source_path, target_path))
local copied = assert(io.open(target_path, "rb"))
check("真实复制多块内容一致", copied:read("*a") == payload)
copied:close()
assert(FileIO.write(source_path, "不得覆盖"))
check("真实独占创建拒绝已有目标", not FileIO.publish_new(source_path, target_path))
copied = assert(io.open(target_path, "rb"))
check("真实拒绝后原目标完整", copied:read("*a") == payload)
copied:close()
os.remove(source_path); os.remove(target_path)
package.loaded["ffi"] = real_ffi

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
