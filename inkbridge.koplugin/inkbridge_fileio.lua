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

-- 共享存储不支持硬链接时，以 O_EXCL 独占创建；绝不以普通 rename 覆盖。
-- 复制期间新文件可见，只有完整关闭后才向调用方报告成功。
local function copy_new(ffi, tmp, path, active)
    local source = io.open(tmp, "rb")
    if not source then return nil, "无法读取下载暂存文件。" end
    -- open 是可变参数接口，权限参数必须显式传入整数。
    local fd = ffi.C.open(path, 193, ffi.cast("unsigned int", 384)) -- O_WRONLY|O_CREAT|O_EXCL，0600
    if fd < 0 then
        local code = ffi.errno()
        source:close()
        return nil, "目标已存在或无法创建新文件。", code
    end
    local safe, copied = pcall(function()
        while true do
            if active and not active() then return false end
            local chunk, err = source:read(65536)
            if not chunk then return err == nil end
            local offset = 0
            while offset < #chunk do
                local written = tonumber(ffi.C.write(fd, ffi.cast("const char *", chunk) + offset, #chunk - offset))
                if not written or written <= 0 then return false end
                offset = offset + written
            end
        end
    end)
    local closed_source = source:close()
    local closed_target = ffi.C.close(fd) == 0
    if not safe or not copied or not closed_source or not closed_target then
        local removed = os.remove(path)
        return nil, removed and "下载文件复制失败，已清理未完成文件。"
            or ("下载文件复制失败，请删除未完成文件：" .. path)
    end
    os.remove(tmp)
    return true
end

-- 优先原子发布；不支持时独占复制，不能用“检查不存在 + rename”模拟不覆盖。
function FileIO.publish_new(tmp, path, active)
    if jit and jit.os == "Windows" then return os.rename(tmp, path) end
    local ffi = require("ffi")
    ffi.cdef[[long syscall(long number, ...); int link(const char *oldpath, const char *newpath);
        int open(const char *pathname, int flags, ...);
        long write(int fd, const void *buf, unsigned long count); int close(int fd);]]
    -- Kindle旧libc和Android未必导出renameat2，直接使用Linux系统调用。
    local numbers = { x64 = 316, x86 = 353, arm = 382, arm64 = 276 }
    local number = numbers[jit.arch]
    if number then
        local result = ffi.C.syscall(ffi.cast("long", number), ffi.cast("int", -100),
            ffi.cast("const char *", tmp), ffi.cast("int", -100), ffi.cast("const char *", path), ffi.cast("unsigned int", 1))
        if result == 0 then return true end
        local code = ffi.errno()
        if code ~= 38 and code ~= 22 and code ~= 95 and code ~= 1 then return nil, "目标已存在或无法原子保存。", code end
    end
    -- Android FUSE 的硬链接也可能返回 EACCES；独占创建仍由内核重新检查权限。
    if ffi.C.link(tmp, path) ~= 0 then
        local code = ffi.errno()
        if code == 1 or code == 13 or code == 95 or code == 38 or code == 22 then return copy_new(ffi, tmp, path, active) end
        return nil, "当前存储无法安全发布新文件。", code
    end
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
