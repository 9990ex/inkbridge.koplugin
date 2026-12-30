-- 看板图片校验。网络传输复用墨桥的 WebDAV 模块。
local PNG = {}
local limit = 1024 * 1024
-- PNG 签名、IHDR、1072×1448、8 位灰度、标准压缩和滤波、无隔行扫描。
local header = "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\4\48\0\0\5\168\8\0\0\0\0"
PNG._header_for_tests = header

function PNG.validPath(path)
    if type(path) ~= "string" or #path == 0 or #path > 512 or path:sub(1, 1) == "/"
            or path:find("[%c%s?#\\]") or path:find("..", 1, true) then return false end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." or part:sub(1, 1) == "." then return false end
    end
    return path:lower():sub(-4) == ".png"
end

function PNG.cached(path)
    if require("libs/libkoreader-lfs").symlinkattributes(path, "mode") ~= "file" then return false end
    local file = io.open(path, "rb")
    if not file then return false end
    local size = file:seek("end")
    local ok = size and size > #header and size <= limit and file:seek("set", 0)
        and file:read(#header) == header
    file:close()
    return ok
end

-- 后台收到了相同图片时，跳过重复解码、替换和墨水屏全刷。仅在子进程比较。
PNG.unchanged = "dashboard_unchanged"
local function identical(path, current)
    if not PNG.cached(current) then return false end
    local a = io.open(path, "rb")
    if not a then return false end
    local b = io.open(current, "rb")
    if not b then a:close(); return false end
    local same = false
    for _ = 1, limit / 16384 + 1 do
        local x, err1 = a:read(16384)
        local y, err2 = b:read(16384)
        if err1 or err2 or x ~= y then break end
        if not x then same = true; break end
    end
    a:close()
    b:close()
    return same
end

function PNG.validate(path, current)
    if not PNG.cached(path) then return false, "需要 1072×1448 的 8 位灰度非隔行 PNG。" end
    if current and identical(path, current) then return false, PNG.unchanged end
    local decoded, image = require("ffi/png").decodeFromFile(path, 1)
    if not decoded then return false, "PNG 解码失败。" end
    require("ffi").C.free(image.data)
    if image.width ~= 1072 or image.height ~= 1448 or image.ncomp ~= 1 then
        return false, "看板尺寸或颜色格式不匹配。"
    end
    return true
end

return PNG
