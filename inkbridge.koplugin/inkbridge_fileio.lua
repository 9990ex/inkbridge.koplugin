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
