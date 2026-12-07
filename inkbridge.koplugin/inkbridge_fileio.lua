-- 写入临时文件并完整关闭后再替换目标，供记录和进度快照共用。
local FileIO = {}

local function replace(tmp, path)
    local ok, err, code = os.rename(tmp, path)
    if ok then return true end

    -- POSIX rename 原子覆盖；Windows 的 EEXIST 需要借助备份完成替换。
    if not (jit and jit.os == "Windows" and code == 17) then return false, err end
    local backup = tmp .. ".old"
    ok, err = os.rename(path, backup)
    if not ok then return false, err end

    ok, err = os.rename(tmp, path)
    if not ok then
        local restored, restore_err = os.rename(backup, path)
        if not restored then
            return false, tostring(err) .. "; 原文件保留在 " .. backup .. "：" .. tostring(restore_err)
        end
        return false, err
    end
    os.remove(backup)
    return true
end

-- 原子发布新文件，不能用“检查不存在 + rename”模拟不覆盖。
function FileIO.publish_new(tmp, path)
    if jit and jit.os == "Windows" then return os.rename(tmp, path) end
    local ffi = require("ffi")
    ffi.cdef[[long syscall(long number, ...); int link(const char *oldpath, const char *newpath);]]
    -- Kindle旧libc和Android未必导出renameat2，直接使用Linux系统调用。
    local numbers = { x64 = 316, x86 = 353, arm = 382, arm64 = 276 }
    local number = numbers[jit.arch]
    if number then
        local result = ffi.C.syscall(ffi.cast("long", number), ffi.cast("int", -100),
            ffi.cast("const char *", tmp), ffi.cast("int", -100), ffi.cast("const char *", path), ffi.cast("unsigned int", 1))
        if result == 0 then return true end
        local code = ffi.errno()
        if code ~= 38 and code ~= 22 and code ~= 95 then return nil, "目标已存在或无法原子保存。", code end
    end
    -- 老内核退回同文件系统硬链接；不支持的存储明确失败，不降级为可能覆盖的rename。
    if ffi.C.link(tmp, path) ~= 0 then return nil, "当前存储无法安全发布新文件。", ffi.errno() end
    os.remove(tmp)
    return true
end

function FileIO.write(path, content, suffix)
    local tmp = path .. (suffix or ".tmp")
    local file, err = io.open(tmp, "wb")
    if not file then return false, err end

    local written, write_err = file:write(content)
    local closed, close_err = file:close()
    if not written or not closed then
        os.remove(tmp)
        return false, write_err or close_err
    end

    local ok, replace_err = replace(tmp, path)
    if not ok then os.remove(tmp) end
    return ok, replace_err
end

return FileIO
