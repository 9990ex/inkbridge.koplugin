-- 自动更新安装器的拒绝路径测试；不写真实插件目录、不联网。
local script_path = arg and arg[0] or "tests/update_install_spec.lua"
local script_dir = script_path:match("^(.*)[/\\][^/\\]*$") or "."
local PLUGIN_DIR = script_dir .. "/../inkbridge.koplugin"
local Update = dofile(PLUGIN_DIR .. "/inkbridge_update.lua")
package.loaded["inkbridge_update"] = Update
local Installer = dofile(PLUGIN_DIR .. "/inkbridge_update_install.lua")

local passed, failed = 0, 0
local function check(label, condition)
    if condition then passed = passed + 1; print("    PASS  " .. label)
    else failed = failed + 1; print("    FAIL  " .. label) end
end

local hash = string.rep("a", 64)
local opened, renamed, purged = 0, 0, 0
local entries = {}
local extraction_mode, archive_closes = nil, 0
local fake_archive = { Reader = {} }
function fake_archive.Reader:new()
    return setmetatable({}, { __index = {
        open = function(self) self.err = nil; opened = opened + 1; return true end,
        iterate = function(self)
            local index = 0
            return function()
                index = index + 1
                if opened % 2 == 0 and index == 4 then
                    if extraction_mode == "error" then self.err = "truncated archive"; return end
                    if extraction_mode == "missing" then return end
                    if extraction_mode == "exception" then error("iterate failed") end
                    if extraction_mode == "extra" then
                        return { path = "inkbridge.koplugin/unexpected.lua", mode = "file", size = 20 }
                    end
                    if extraction_mode == "extra_root" then
                        return { path = "unexpected.txt", mode = "file", size = 20 }
                    end
                    if extraction_mode == "duplicate" then return entries[3] end
                    if extraction_mode == "license_mode" then
                        return { path = "LICENSE", mode = "directory", size = 0 }
                    end
                    if extraction_mode == "license_size" then
                        return { path = "LICENSE", mode = "file", size = 99 }
                    end
                    if extraction_mode == "mode" or extraction_mode == "size" then
                        return { path = entries[index].path,
                            mode = extraction_mode == "mode" and "directory" or "file",
                            size = extraction_mode == "size" and 0 or entries[index].size }
                    end
                end
                return entries[index]
            end
        end,
        extractToPath = function()
            if extraction_mode == "extract" then return nil, "disk full" end
            return true
        end,
        close = function() archive_closes = archive_closes + 1 end,
    } })
end
local deps = {
    lfs = { attributes = function() return nil end },
    util = { makePath = function() return true end },
    ffiUtil = { dirname = function(path) return path:match("^(.*)/[^/]+$") end,
                purgeDir = function() purged = purged + 1; return true end },
    Archiver = fake_archive,
    hash_file = function() return hash end,
    read_file = function() return 'return { version = "0.3.21-alpha" }' end,
    digest_matches = Update.digest_matches,
    rename = function() renamed = renamed + 1; return true end,
}

local ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", nil,
    "0.3.21-alpha", deps)
check("缺少 SHA-256 拒绝安装", not ok and err:find("SHA%-256") ~= nil)
check("缺摘要时不打开 ZIP", opened == 0)
check("缺摘要时不替换插件", renamed == 0)

ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. string.rep("b", 64),
    "0.3.21-alpha", deps)
check("摘要不匹配拒绝安装", not ok and err:find("不匹配", 1, true) ~= nil)
check("摘要不匹配时不打开 ZIP", opened == 0)
check("摘要不匹配时不替换插件", renamed == 0)

entries = {
    { path = "inkbridge.koplugin/", mode = "directory", size = 0 },
    { path = "inkbridge.koplugin/../escape.lua", mode = "file", size = 10 },
}
ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash,
    "0.3.21-alpha", deps)
check("ZIP 路径穿越拒绝安装", not ok and err:find("不安全路径", 1, true) ~= nil)
check("恶意 ZIP 在解压前关闭并清理暂存目录", opened == 1 and purged == 1)
check("恶意 ZIP 不触碰当前插件", renamed == 0)

entries = {
    { path = "inkbridge.koplugin/", mode = "directory", size = 0 },
    { path = "inkbridge.koplugin/main.lua", mode = "file", size = 100 },
    { path = "inkbridge.koplugin/_meta.lua", mode = "file", size = 40 },
    { path = "LICENSE", mode = "file", size = 10 },
}
deps.lfs.attributes = function(path)
    if path:match("/main.lua$") then return "file" end
    return nil
end
deps.rename = function() renamed = renamed + 1; return true end
ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash,
    "v0.3.21-alpha", deps)
check("有效更新完成替换", ok == true)
check("有效更新先备份再安装", renamed == 2)

-- 用实际元数据验证老安装器依赖的版本字面量，不生成安装包。
do
    local file = assert(io.open(PLUGIN_DIR .. "/_meta.lua", "rb"))
    local metadata = file:read("*a")
    file:close()
    local read_file = deps.read_file
    deps.read_file = function() return metadata end
    renamed = 0
    local version = dofile(PLUGIN_DIR .. "/_meta.lua").version
    ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash, "v" .. version, deps)
    check("实际元数据与当前标签匹配", ok and renamed == 2)
    renamed = 0
    ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash, "v1.0.0", deps)
    check("安装时标签须逐字匹配包内版本", not ok and err:find("版本不一致", 1, true) and renamed == 0)
    deps.read_file = read_file
end

renamed = 0
deps.rename = function()
    renamed = renamed + 1
    if renamed == 2 then return nil, "simulated replace failure" end
    return true
end
ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash,
    "0.3.21-alpha", deps)
check("替换失败报告失败", not ok and err:find("已恢复旧版本", 1, true) ~= nil)
check("替换失败后尝试恢复备份", renamed == 3)

entries[#entries + 1] = { path = "inkbridge.koplugin/required.lua", mode = "file", size = 20 }
for _, mode in ipairs({ "error", "missing", "extra", "extra_root", "duplicate", "mode", "size",
    "license_mode", "license_size", "exception", "extract" }) do
    opened, renamed = 0, 0
    extraction_mode = mode
    local old_purged, old_closes = purged, archive_closes
    ok, err = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash,
        "0.3.21-alpha", deps)
    check("第二遍解压不完整拒绝安装 " .. mode, not ok)
    check("第二遍解压失败不替换原插件 " .. mode, renamed == 0)
    check("第二遍解压失败清理暂存目录 " .. mode, purged == old_purged + 1)
    check("第二遍解压失败关闭归档 " .. mode, archive_closes == old_closes + 2)
end

extraction_mode, opened = nil, 0
local function migrate_case(mode)
    local fail_replace = mode == "replace" or mode == "restore_snapshot"
    local files = {
        ["/plugins/inkbridge.koplugin"] = "directory",
        ["/plugins/inkbridge.koplugin/moon_backup"] = "directory",
        ["/plugins/inkbridge.koplugin/moon_backup/old.po.bak"] = "file",
    }
    if mode == "collision" then
        files["/plugins/inkbridge.koplugin.moon_backup"] = "directory"
        files["/plugins/inkbridge.koplugin.moon_backup/previous.po.bak"] = "file"
    end
    local probes, moves = 0, 0
    if mode == "no_snapshots" then
        files["/plugins/inkbridge.koplugin/moon_backup"] = nil
        files["/plugins/inkbridge.koplugin/moon_backup/old.po.bak"] = nil
    end
    local function attributes(path)
        if path:find(".koplugin.moon_backup", 1, true) then
            probes = probes + 1
            if mode == "full" and probes <= 513 then return "directory" end
            if mode == "occupied" and moves > 0 then return "directory" end
        end
        if files[path] then return files[path] end
        if path:match("inkbridge%.koplugin/main%.lua$") then return "file" end
    end
    local fail_once = fail_replace
    local function rename(from, to)
        moves = moves + 1
        if mode == "migrate" and from == "/plugins/inkbridge.koplugin.update-backup/moon_backup" then
            return nil, "snapshot move fault"
        end
        if mode == "restore_snapshot" and from == "/plugins/inkbridge.koplugin.moon_backup" then
            return nil, "snapshot restore fault"
        end
        if fail_once and from == "/plugins/inkbridge.koplugin.update-new/inkbridge.koplugin" then
            fail_once = false
            return nil, "replace fault"
        end
        if not files[from] then return nil, "missing source" end
        local moved = {}
        for path, mode in pairs(files) do
            if path == from or path:sub(1, #from + 1) == from .. "/" then
                moved[to .. path:sub(#from + 1)] = mode
            end
        end
        for path in pairs(moved) do
            local old = from .. path:sub(#to + 1)
            files[old] = nil
        end
        for path, mode in pairs(moved) do files[path] = mode end
        return true
    end
    local function purge(root)
        local gone = {}
        for path in pairs(files) do
            if path == root or path:sub(1, #root + 1) == root .. "/" then gone[#gone + 1] = path end
        end
        for _, path in ipairs(gone) do files[path] = nil end
        return true
    end
    local case_deps = {
        lfs = { attributes = attributes },
        util = { makePath = function(path) files[path] = "directory"; return true end },
        ffiUtil = { dirname = deps.ffiUtil.dirname, purgeDir = purge },
        Archiver = { Reader = { new = function()
            return {
                open = function() return true end, close = function() end,
                iterate = function()
                    local i = 0
                    return function() i = i + 1; return entries[i] end
                end,
                extractToPath = function(_, _, path) files[path] = "file"; return true end,
            }
        end } },
        hash_file = function() return hash end,
        read_file = deps.read_file,
        digest_matches = Update.digest_matches,
        attributes = attributes, rename = rename, purge = purge,
        remove = function(path) files[path] = nil end,
    }
    local installed = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash,
        "0.3.21-alpha", case_deps)
    local snapshot = (fail_replace or mode == "migrate") and "/plugins/inkbridge.koplugin/moon_backup/old.po.bak"
        or "/plugins/inkbridge.koplugin.moon_backup/old.po.bak"
    return installed, files[snapshot] == "file", files["/plugins/inkbridge.koplugin"] == "directory", files, probes, moves
end
local installed, kept, plugin_alive, migrated_files = migrate_case("success")
check("在线更新将旧Moon快照迁出插件目录保留", installed and kept)
check("迁移快照后新插件正常安装", plugin_alive)
check("升级替换后入口文件完整保留", migrated_files["/plugins/inkbridge.koplugin/main.lua"] == "file")
local rolled, restored, restored_plugin = migrate_case("replace")
check("替换失败回滚旧Moon快照", not rolled and restored)
check("替换失败恢复原插件目录", restored_plugin)
local move_ok, original_kept, original_plugin = migrate_case("migrate")
check("快照迁移失败拒绝更新并保留原快照", not move_ok and original_kept and original_plugin)
local restore_ok, _, _, rescue_files = migrate_case("restore_snapshot")
check("快照恢复失败仍保留独立快照和旧插件", not restore_ok
    and rescue_files["/plugins/inkbridge.koplugin.moon_backup/old.po.bak"] == "file"
    and rescue_files["/plugins/inkbridge.koplugin.update-backup"] == "directory")
local collision_ok, _, _, collision_files = migrate_case("collision")
check("迁移目标重名时另选目录不覆盖原快照", collision_ok
    and collision_files["/plugins/inkbridge.koplugin.moon_backup/previous.po.bak"] == "file"
    and collision_files["/plugins/inkbridge.koplugin.moon_backup-2/old.po.bak"] == "file")
local full_ok, _, _, full_files, probes, moves = migrate_case("full")
check("备份重名最多查询 512 次，未移动原插件", not full_ok and probes == 512 and moves == 0)
check("重名过多保留旧快照并清理暂存", full_files["/plugins/inkbridge.koplugin/moon_backup/old.po.bak"] == "file"
    and not full_files["/plugins/inkbridge.koplugin.update-new"])
local racing, _, _, changed_files = migrate_case("occupied")
check("迁移途中目标被占用时恢复原插件和备份", not racing and changed_files["/plugins/inkbridge.koplugin/moon_backup/old.po.bak"] == "file")
local no_old, _, _, _, skipped = migrate_case("no_snapshots")
check("没有旧快照时不查询迁移目录", no_old and skipped == 0)
opened, renamed, extraction_mode = 0, 0, nil
entries[#entries + 1] = { path = "inkbridge.koplugin/moon_backup/fake.po.bak", mode = "file", size = 1 }
ok = Installer.install("update.zip", "/plugins/inkbridge.koplugin", "sha256:" .. hash, "0.3.21-alpha", deps)
check("更新包携带用户备份目录拒绝安装", not ok and renamed == 0)

print(string.format("\n合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
