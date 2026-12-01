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

print(string.format("合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
