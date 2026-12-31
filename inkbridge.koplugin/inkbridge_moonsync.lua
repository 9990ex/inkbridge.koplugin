-- inkbridge_moonsync.lua ——「从静读天下(Moon+ Reader)读取进度」。
--
-- 静读天下把每本书的进度写在云端 `<书名>.epub.po`(单行纯文本)。
-- 格式示例与解析逻辑见 inkbridge_moon.lua：
--   `*` 阅读单元序号(0 基,由 EPUB 导航与 spine 合并建立)—— 不等同 KOReader DocFragment
--   `#` 阅读单元内的显示偏移，中文 EPUB 的分隔、段内空格和扩展汉字会影响计数
--   `:%` 只作整书字符比例粗校验；首字段是上传设备标识，写回使用本机来源；`@` 沿用。
--
-- 本模块负责:
--   1) 按**用户指定**的目录取回当前书的 .po(**只读**,绝不改动静读天下的文件);
--   2) 解析出 Moon+ 阅读单元序号与单元内字符偏移;
--   3) 累加前置可读正文,换成整本 Unicode 字符坐标,并按字符坐标取正文锚点;
--   4) KOReader 全文唯一命中后才交给 WebDAV.confirm_jump,不使用 DocFragment 对照。
--
-- 为什么自己发 GET 而不用云端 provider:
--   provider 的 downloadFile 本身也是直连 GET(providers/webdav.lua:142),
--   但它把地址拆成 base.address + server.url 两段,无法指向目标目录之外。
--   自己发请求后,目录既可以是"相对当前 WebDAV 目标",也可以是"从服务器根算起的绝对路径",
--   而且完全不依赖 provider 的内部实现。
--
-- 为什么用"文本锚点"而不是直接拼 xpointer:分页模式下 KOReader 的 GotoXPointer 会把
-- xpointer 换算成页码,而直接拼 DOM 路径又依赖每本书的元素嵌套;文本锚点是已验证可用、
-- 且与 DOM 结构无关的路子。直接拼 xpointer 留作后续优化(更快,但要先验证结构一致)。

local Moon        = require("inkbridge_moon")
local Life = require("inkbridge_lifecycle")
local Txt         = require("inkbridge_moontxt")
local WebDAV      = require("inkbridge_webdav")
local Material = require("inkbridge_material")
local ConfirmBox = Material.widget("confirmbox")
local InfoMessage = Material.widget("infomessage")
local ButtonDialog = Material.widget("buttondialog")
local InputDialog = Material.widget("inputdialog")
local UIManager   = require("ui/uimanager")

local Moonsync = {}

-- 默认目录仅作占位提示;实际以用户设置为准(见 设置 → 静读天下同步目录)。
Moonsync.DEFAULT_DIR = "Apps/Books/.Moon+/Cache"
Moonsync.SNIPPET_LEN = 48
Moonsync.PCT_TOLERANCE = 3
Moonsync.DIR_SETTING = "inkbridge_moon_dir"
Moonsync.TXT_SETTING = "inkbridge_moon_txt_profile"
Moonsync.TXT_PROFILES = {
    { id = "phone_indent", name = "手机 · 开启段落缩进", block_size = 4096, indent = true },
    { id = "phone_plain", name = "手机 · 关闭段落缩进", block_size = 4096, indent = false },
    { id = "tablet_indent", name = "平板 · 开启段落缩进", block_size = 8192, indent = true },
    { id = "tablet_plain", name = "平板 · 关闭段落缩进", block_size = 8192, indent = false },
}
function Moonsync.get_txt_profile()
    local id = G_reader_settings and G_reader_settings:readSetting(Moonsync.TXT_SETTING)
    for _, profile in ipairs(Moonsync.TXT_PROFILES) do
        if profile.id == id then return profile end
    end
    return nil, "请先在「同步设置 → TXT 设备与缩进」中选择静读天下使用的设备类型和段落缩进。"
end

function Moonsync.set_txt_profile(id)
    for _, profile in ipairs(Moonsync.TXT_PROFILES) do
        if profile.id == id and G_reader_settings then
            G_reader_settings:saveSetting(Moonsync.TXT_SETTING, id)
            return true
        end
    end
    return false
end

-- ── 兼容平台 ──────────────────────────────────────────────────────────────
--
-- 这个模块的名字(mini/moonsync)会一直让人以为它只服务静读天下,但"从另一台设备
-- 的阅读器里把进度捞出来"这件事,机制是通用的:**一份云端进度文件 + 一套
-- (章节序号, 章内字符偏移) 的换算**。差别只在文件长什么样、放在哪个目录。
--
-- 所以这里把"平台"显式列出来。status 有三种:
--   ok          —— 格式已用真机数据破译并验证过,能读能写;
--   todo        —— **只有外壳,没有解码器**。菜单里明写「格式待破译」,
--                  绝不会静默地去猜别人的格式 —— 猜错的表现是"跳到书里随便一个地方",
--                  用户几乎不可能察觉,这比直接报错危险得多;
--   unsupported —— 格式**已经破译完了**,但那边的通道读不懂 KOReader 的位置。
--                  接上去最坏的结果不是"没效果",而是**把对方拖回前面**:
--                  写回一份更晚的时间戳 + 一个它认不出的位置,它按时间戳接受了,
--                  位置却没动;等它自己再写回时,旧位置就成了"新的"。
--                  所以这种平台在菜单里明写「不建议接」,并告诉用户该走哪条路。
Moonsync.PLATFORMS = {
    {
        id     = "moon",
        name   = "静读天下（Moon+ Reader）",
        short  = "静读天下",
        dir    = "Apps/Books/.Moon+/Cache",
        ext    = ".po",
        status = "ok",
    },
    {
        id     = "legado",
        name   = "开源阅读（Legado）",
        short  = "开源阅读",
        dir    = nil,
        ext    = nil,
        status = "todo",
        note   = "格式待破译；需要先在真机上拿到它的进度文件样本",
    },
    {
        id     = "readest",
        name   = "Readest",
        short  = "Readest",
        dir    = nil,
        ext    = nil,
        status = "unsupported",
        note   = "它的 WebDAV 通道只认 EPUB CFI，读不懂 KOReader 的 xpointer",
        advice = "位置不会动：Readest 的 WebDAV 通道应用进度时只看 EPUB 位置（epubcfi(...)），"
              .. "不解析 KOReader 的 xpointer，墨桥写进去它也不会跳。\n"
              .. "更麻烦的是它会按时间戳接受这次写入 —— 一个更早的位置也会被当成「最新」，"
              .. "把你在 Readest 里读到的进度拖回前面。\n\n"
              .. "该走哪条路（都是免费的）：\n"
              .. "· Readest 里：设置 → 阅读同步 → KOReader，位置用的就是 xpointer；\n"
              .. "· KOReader 里：装官方插件 readest.koplugin（走 Readest 云）。",
    },
}
Moonsync.PLATFORM_SETTING = "inkbridge_platform"
Moonsync.DEFAULT_PLATFORM = "moon"

-- 按 id 找平台;找不到就当默认平台(老的设置文件里没有这一项)。
function Moonsync.platform(id)
    local want = id or Moonsync.DEFAULT_PLATFORM
    for _, p in ipairs(Moonsync.PLATFORMS) do
        if p.id == want then return p end
    end
    return Moonsync.PLATFORMS[1]
end

function Moonsync.get_platform()
    local raw = G_reader_settings and G_reader_settings:readSetting(Moonsync.PLATFORM_SETTING)
    return Moonsync.platform(raw)
end

-- 「这个平台为什么用不了」的话,**只在这里写一遍**。
--
-- 曾经「格式待破译」这句话在四个地方各写了一遍(菜单标签、目录项帮助、点它的弹窗、
-- 列目录失败的原因),加第三种状态时必然改漏一处,然后四处自相矛盾 ——
-- 用户看到的解释取决于他是从哪个入口点进来的,这是最坏的一种不一致。
Moonsync.STATUS_LABEL = {
    todo        = "格式待破译",
    unsupported = "不建议接",
}

-- 菜单里显示的名字:能用的直接用名字,用不了的挂上状态,让人一眼知道为什么点不动。
function Moonsync.platform_label(p)
    local tag = p and p.status and Moonsync.STATUS_LABEL[p.status]
    if not tag then return (p and p.name) or "?" end
    return p.name .. "（" .. tag .. "）"
end

-- 不可用平台的说明。full=true 给"该怎么办"(点它的弹窗),
-- full=false 给一句话原因(帮助文字、列目录失败的原因)。
function Moonsync.platform_reason(p, full)
    if not p then return "没有这个平台" end
    if p.status == "unsupported" then
        if full then
            return "墨桥：" .. p.name .. " 这条路走不通。\n\n" .. (p.advice or p.note or "")
        end
        return p.note or (p.name .. " 这条路走不通")
    end
    if full then
        return "墨桥：" .. p.name .. " 的进度文件格式还没破译，暂时不能同步。\n"
            .. "需要先在真机上拿到它的进度文件样本。"
    end
    return p.note or (p.name .. " 的进度文件格式还没破译")
end

-- 这个平台的进度文件长什么样(纯函数,便于测试)。
--
-- `ext` 为空表示"还不知道它叫什么" —— 这时**任何**文件都不认,而不是退化成
-- "全部认下"。宁可一个都认不出,也不能把一本电子书当进度文件读进来。
function Moonsync.is_progress_file(name, plat)
    if type(name) ~= "string" or name == "" then return false end
    local p = plat or Moonsync.get_platform()
    local ext = p and p.ext
    if type(ext) ~= "string" or ext == "" then return false end
    local tail = name:sub(-#ext):lower()
    return tail == ext:lower()
end

-- 切换平台。**必须连带处理目录**:两个平台的目录完全不同,留着上一家的目录
-- 会让新平台去读旧平台的文件夹(读不到还好,读到了就是灾难)。
function Moonsync.set_platform(id)
    local p = Moonsync.platform(id)
    if G_reader_settings then
        G_reader_settings:saveSetting(Moonsync.PLATFORM_SETTING, p.id)
        if p.dir then
            G_reader_settings:saveSetting(Moonsync.DIR_SETTING, Moon.normalize_dir(p.dir, p.dir))
        end
    end
    return p
end

-- 当前目录设置。**刻意不做自动探测**:目录猜错会读到别的书的进度,
-- 而这类错误用户很难察觉,所以宁可让他填一次。
function Moonsync.default_dir()
    local p = Moonsync.get_platform()
    return (p and p.dir) or Moonsync.DEFAULT_DIR
end

function Moonsync.get_dir()
    local raw = G_reader_settings and G_reader_settings:readSetting(Moonsync.DIR_SETTING)
    return Moon.normalize_dir(raw, Moonsync.default_dir())
end

function Moonsync.set_dir(dir)
    if G_reader_settings then
        G_reader_settings:saveSetting(Moonsync.DIR_SETTING, Moon.normalize_dir(dir, Moonsync.default_dir()))
    end
end

-- 把云浏览器里选中的那一层,换算成"静读天下同步目录"该存的值。
--
-- 两种合法落点:
--   * 在**墨桥同步目录之内** → 存**相对路径**(与默认值同一种形态;以后改「墨桥同步目录」,
--     它会跟着走 —— 这是大多数人的期望);
--   * 在它**之外**(服务器上的别处) → 存**以 / 开头的绝对路径**(Moon.build_folder 认这种,
--     从服务器根算起)。代价是它不再跟着「墨桥同步目录」变动,这点在提示里说明。
-- 选中"就是墨桥同步目录本身"是**不合法**的:空路径会被 normalize_dir 换成默认目录,
-- 存下去等于把用户刚选的目录悄悄改掉 —— 宁可说清楚,也不能存一个假值。
--
-- 返回 dir 或 nil + 原因(不抛异常)。
function Moonsync.dir_from_chosen(target_root, chosen_url)
    local strip = function(s) return (tostring(s or ""):gsub("^/+", ""):gsub("/+$", "")) end
    local chosen = strip(chosen_url)
    local target = strip(Moon.normalize_dir(target_root, ""))
    if chosen == "" then return nil, "没有选中任何目录。" end
    if target == "" then
        -- 没有目标可比:只能按"从服务器根算起"记,这是唯一无歧义的表示。
        return "/" .. chosen
    end
    if chosen == target then
        return nil, "选中的就是「墨桥同步目录」本身。\n"
            .. "空目录没法表示（会被当成默认目录），所以要么往下再选一层，"
            .. "要么把「墨桥同步目录」上移一层。"
    end
    local prefix = target .. "/"
    if chosen:sub(1, #prefix) == prefix then
        return chosen:sub(#prefix + 1)
    end
    return "/" .. chosen
end

-- 选完之后的完整动作:校验服务器 → 换算 → 保存。
-- 单独一个函数是为了能直接测 —— 这里每一步错了都**不报错**,
-- 只是"读不到进度",最坏的情况是安静地读到别的书的进度。
-- 返回 ok, 提示文字(成功与失败都给一句,调用方直接显示)。
function Moonsync.apply_dir_choice(plugin, chosen)
    local name = Moonsync.get_platform().short or "平台"
    if type(chosen) ~= "table" then return false, "墨桥：没有选中任何目录。" end
    local saved = (plugin and plugin.server) or {}
    -- 换了服务器就等于换了命名空间:选中的路径是相对**那台**服务器的,
    -- 而墨桥取文件时永远是拼在已保存的那台上。放进来的话,表现就是"能取到路径但读不到"。
    -- 只在**已保存的目标里确实有地址**时才比:老版本存下来的目标可能没有 address 字段,
    -- 那种情况下没有可比的对象,照常按"从服务器根算起"存绝对路径即可(见 dir_from_chosen)。
    if type(saved.address) == "string" and saved.address ~= ""
            and chosen.address ~= saved.address then
        return false, "墨桥：选中的目录在另一台服务器上：\n" .. tostring(chosen.address)
            .. "\n请先在「墨桥同步目录」里切到它，再回来选这一层。"
    end
    local dir, err = Moonsync.dir_from_chosen(saved.url, chosen.url)
    if not dir then return false, "墨桥：" .. tostring(err) end
    Moonsync.set_dir(dir)
    return true, "墨桥：" .. name .. "同步目录已保存：\n" .. Moonsync.get_dir()
end

local function show(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 4 })
end

-- 手动输入目录。**只在云浏览器不可用时兜底**(旧版/被裁剪的 KOReader),不是主路径。
--
-- 但它必须存在:否则这种机器上"选目录"就彻底没有入口了,而目录又必须选一次。
-- 预填当前值、保存时去首尾空白、空输入不写设置 —— 空会被 normalize_dir 换成默认目录,
-- 那等于用户什么都没干却把设置改了。
function Moonsync.ask_dir(on_done)
    local plat = Moonsync.get_platform()
    local dialog
    dialog = InputDialog:new{
        title = (plat.short or plat.name) .. "同步目录",
        description = "相对当前 WebDAV 目标，例如 " .. tostring(Moonsync.default_dir()) .. "\n"
            .. "以 / 开头表示从服务器根算起。\n"
            .. "当前：" .. Moonsync.get_dir(),
        input = Moonsync.get_dir(),
        buttons = {{
            { text = "取消", callback = function() UIManager:close(dialog) end },
            { text = "保存", is_enter_default = true, callback = function()
                local dir = dialog:getInputText()
                dir = dir and dir:gsub("^%s+", ""):gsub("%s+$", "") or ""
                UIManager:close(dialog)
                if dir == "" then
                    show("墨桥：目录不能为空。")
                    return
                end
                Moonsync.set_dir(dir)
                show("墨桥：" .. (plat.short or plat.name) .. "同步目录已保存：\n" .. Moonsync.get_dir())
                if type(on_done) == "function" then on_done() end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 直接取回 .po 的文本内容;返回 内容 或 nil + 原因(不抛异常)。
-- filename 可选:不给就按当前书自动推。**手动选文件**时由调用方传进来 ——
-- 有些书的云端文件名和本机文件名并不一致,自动推必然推不出来。
function Moonsync.fetch_po(plugin, filename)
    local doc = plugin and plugin.ui and plugin.ui.document
    if not doc or type(doc.file) ~= "string" then return nil, "当前没有打开的书" end

    local server = plugin and plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        return nil, "还没有设置 WebDAV 目标"
    end

    filename = filename or Moon.po_filename(doc.file)
    if not filename then return nil, "无法确定这本书的文件名" end

    local url = Moon.build_url(server.address, server.url, Moonsync.get_dir(), filename)

    local code, status, body, err = Moonsync.request(server, url, "GET")
    if not code then return nil, "读取失败：" .. tostring(err) end
    if code ~= 200 then
        return nil, string.format("服务器返回 %s（%s）", tostring(code), tostring(status or "")), code
    end
    if body == "" then return nil, "拿到的是空文件" end
    if body:sub(1, 1) == "<" then
        return nil, "拿到的是网页而不是进度文件（地址或权限可能不对）"
    end
    return body
end

-- 从已打开的归档里解析出 (spine 正文章节表, opf 所在目录)。调用方负责关闭归档。
-- 单独抽出来是因为**两个方向都要用**:读取只要一章,写回算 `:%` 要遍历全书。
local function spine_of(arc)
    local opf_key
    pcall(function()
        for entry in arc:iterate() do
            local p = entry.path or entry.key or entry.name
            if p and not opf_key and p:lower():sub(-4) == ".opf" then opf_key = p end
        end
    end)
    if not opf_key then return nil, nil, "EPUB 里没有 .opf" end

    local ok_read, opf = pcall(function() return arc:extractToMemory(opf_key) end)
    if not ok_read or type(opf) ~= "string" then return nil, nil, "读不出 .opf" end

    -- manifest: id → href   注意两点:
    --   * "<item%s" 不会匹配到 <itemref(要求 "item" 后面跟空白);
    --   * 属性引号两种都要认 —— 有的书用单引号。
    --     (不要用 [[...]] 长字符串写这两个模式:内容里的 "]" 会与结束符的 "]" 相邻,
    --      长字符串会提前闭合,导致语法错误。)
    local manifest = {}
    for tag in opf:gmatch("<item%s[^>]*>") do
        local id   = tag:match("id=[\"']([^\"']+)[\"']")
        local href = tag:match("href=[\"']([^\"']+)[\"']")
        if id and href then manifest[id] = href end
    end

    -- Moon+ 先从导航目录建阅读单元，再合并目录未列出的 spine 内容。
    -- guide 的封面声明不决定 *N；保留导航来源，不能再用固定封面偏移。
    local navigation = {}
    local toc_id = opf:match("<spine[^>]*%stoc%s*=%s*[\"']([^\"']+)[\"']")
    for tag in opf:gmatch("<item%s[^>]*>") do
        local id = tag:match("%sid%s*=%s*[\"']([^\"']+)[\"']")
        local href = tag:match("%shref%s*=%s*[\"']([^\"']+)[\"']")
        local media = tag:match("%smedia%-type%s*=%s*[\"']([^\"']+)[\"']")
        local props = tag:match("%sproperties%s*=%s*[\"']([^\"']+)[\"']") or ""
        if href and ((toc_id and id == toc_id) or (not toc_id and media == "application/x-dtbncx+xml")) then
            navigation.ncx = href
        end
        if href and (" " .. props .. " "):find("%snav%s") then navigation.nav = href end
    end

    -- spine 顺序,只保留正文类条目 —— 与 Python 侧验证过的索引口径保持一致。
    -- 但若按扩展名筛完一个都不剩(说明本书命名超出预期),退回未筛选的完整 spine:
    -- 宁可索引可能错位,也不要整本书都读不了。
    local spine_all, spine_html = {}, {}
    for idref in opf:gmatch("<itemref[^>]*idref=[\"']([^\"']+)[\"']") do
        local href = manifest[idref]
        if href then
            spine_all[#spine_all + 1] = href
            if Moon.is_html_href(href) then spine_html[#spine_html + 1] = href end
        end
    end
    local spine = #spine_html > 0 and spine_html or spine_all
    local base = opf_key:match("^(.*)/[^/]*$")
    return spine, (base and base ~= "") and base or "", nil, spine_all, navigation
end

-- 打开归档读某个条目;rar/zip 内部的路径可能是 "OEBPS/Text/x.xhtml" 也可能已是完整路径。
local function extract_any(arc, key, href)
    local data
    pcall(function() data = arc:extractToMemory(key) end)
    if type(data) ~= "string" and href and href ~= key then
        pcall(function() data = arc:extractToMemory(href) end)
    end
    return data
end

-- 只用于归档内路径：解 URI 转义、XML 属性转义和相对路径，不按文件名猜身份。
local function archive_path(base, href)
    local path = tostring(href):gsub("&amp;", "&"):gsub("&quot;", '"'):gsub("&apos;", "'")
    path = path:gsub("%%(%x%x)", function(n) return string.char(tonumber(n, 16)) end)
    local parts = {}
    for part in ((base ~= "" and base .. "/" or "") .. path):gmatch("[^/]+") do
        if part == ".." then
            if #parts == 0 then return nil end
            table.remove(parts)
        elseif part ~= "." then parts[#parts + 1] = part end
    end
    return table.concat(parts, "/")
end

-- 读取 NCX navMap 或 EPUB3 toc nav；不把 page-list/landmarks 计为章节。
local function navigation_hrefs(xml, kind)
    xml = xml:gsub("<!%-%-.-%-%->", "")
    local links, active, depth = {}, false, 0
    for closing, qualified, attrs in xml:gmatch("<(/?)([%w_:]+)([^>]*)>") do
        local name = qualified:match("([^:]+)$"):lower()
        if kind == "ncx" then
            if name == "navmap" then active = closing ~= "/" end
            if active and name == "content" and closing == "" then
                local src = attrs:match("%ssrc%s*=%s*[\"']([^\"']+)[\"']")
                if src then links[#links + 1] = src end
            end
        else
            if name == "nav" then
                if closing == "/" then
                    if active then depth = depth - 1; if depth == 0 then break end end
                elseif active then depth = depth + 1
                else
                    local typ = attrs:match("%sepub:type%s*=%s*[\"']([^\"']+)[\"']") or ""
                    if (" " .. typ .. " "):find("%stoc%s") then active, depth = true, 1 end
                end
            elseif active and name == "a" and closing == "" then
                local href = attrs:match("%shref%s*=%s*[\"']([^\"']+)[\"']")
                if href then links[#links + 1] = href end
            end
        end
    end
    return links
end

-- 已验证的整文件导航：前置漏项合成一个阅读单元，中间/末尾漏项并入前单元。
-- 同文件多锚点、倒序或导航指向 spine 外内容需要另一套字符模型，拒绝猜测。
local function moon_units(arc, base, spine, navigation)
    local selected, nav_key
    for _, kind in ipairs({ "ncx", "nav" }) do
        local href = navigation[kind]
        if href then
            local key = archive_path(base, href)
            local xml = key and extract_any(arc, key, href)
            if type(xml) ~= "string" then return nil, "读不出 EPUB 导航目录" end
            local links = navigation_hrefs(xml, kind)
            if not selected or #links >= #selected then selected, nav_key = links, key end
        end
    end
    if not selected or #selected == 0 then
        if selected then return nil, "EPUB 导航目录没有可识别的阅读单元" end
        local units = {}
        for i = 1, #spine do units[i] = { first = i, last = i } end
        return units
    end
    if #selected == 1 and #spine > 2 then
        return nil, "暂不支持静读天下单目录条目的自动拆章映射"
    end
    local by_path = {}
    for i, href in ipairs(spine) do
        local key = archive_path(base, href)
        if not key or by_path[key] then return nil, "EPUB spine 存在重复或无效路径" end
        by_path[key] = i
    end
    local indices, previous = {}, 0
    local nav_base = nav_key:match("^(.*)/[^/]*$") or ""
    for _, href in ipairs(selected) do
        if href:find("#", 1, true) then return nil, "暂不支持按章内锚点拆分的静读天下目录" end
        local key = archive_path(nav_base, href)
        local index = key and by_path[key]
        if not index or index <= previous then return nil, "EPUB 导航顺序无法可靠对应 spine" end
        indices[#indices + 1], previous = index, index
    end
    local units = {}
    if indices[1] > 1 then units[1] = { first = 1, last = indices[1] - 1 } end
    for i, first in ipairs(indices) do
        units[#units + 1] = { first = first, last = (indices[i + 1] or (#spine + 1)) - 1 }
    end
    return units
end

-- 只读取目标章引用的归档内样式。利用现有归档索引，在解压前检查大小。
local function section_css(arc, key, html)
    local head = html:sub(1, 32768):match("<head[^>]*>(.-)</head>")
    if not head then return end
    head = head:gsub("<!%-%-.-%-%->", "")
    local base = key:match("^(.*)/[^/]*$") or ""
    local sheets, seen, remaining, attempts = {}, {}, 65536, 0
    for tag in head:gmatch("<link%s[^>]*>") do
        local href = tag:match("%shref%s*=%s*[\"']([^\"']+)[\"']")
        if href and tag:match("%srel%s*=%s*[\"']stylesheet[\"']") and not href:find("[:?#]") then
            local path = archive_path(base, href)
            local entry = path and arc.entries and arc.entries[path]
            local size = entry and tonumber(entry.size)
            if size and size > 0 and size <= remaining and not seen[path] then
                seen[path], remaining, attempts = true, remaining - size, attempts + 1
                local css = extract_any(arc, path)
                if type(css) == "string" and #css == size then sheets[#sheets + 1] = css end
                if attempts == 4 then break end
            end
        end
    end
    for style in head:gmatch("<style[^>]*>(.-)</style>") do
        if #style <= remaining then sheets[#sheets + 1] = style; remaining = remaining - #style end
    end
    if #sheets > 0 then return table.concat(sheets, "\n") end
end

-- 读第 section_index(0 基)章的**原始 HTML**。
function Moonsync.section_html(epub_path, section_index, with_display)
    local ok_req, Archiver = pcall(require, "ffi/archiver")
    if not ok_req or type(Archiver) ~= "table" or not Archiver.Reader then
        return nil, "本机没有归档模块,读不了 EPUB"
    end

    local arc = Archiver.Reader:new()
    local ok_open, opened = pcall(function() return arc:open(epub_path) end)
    if not ok_open or not opened then return nil, "打不开 EPUB 文件" end
    local function close() pcall(function() arc:close() end) end

    local spine, base, err = spine_of(arc)
    if not spine then close(); return nil, err end

    local href = spine[section_index + 1]
    if not href then
        close()
        return nil, string.format("章节序号 %d 超出本书范围（本书共 %d 章）",
                                  section_index, #spine)
    end

    local key = (base ~= "") and (base .. "/" .. href) or href
    local html = extract_any(arc, key, href)
    local css
    if with_display and type(html) == "string" then css = section_css(arc, key, html) end
    close()
    if type(html) ~= "string" then return nil, "读不出该章节内容" end
    return html, nil, css
end

-- 读取方向:只要块级文本数组(与既有行为一致)。
function Moonsync.section_blocks(epub_path, section_index)
    local html, err = Moonsync.section_html(epub_path, section_index)
    if not html then return nil, err end
    return Moon.blocks_from_html(html)
end

-- 写回方向:要保留标签名,才能把 KOReader 的 `p[N]` 换算成章内字符偏移。
function Moonsync.section_blocks_tagged(epub_path, section_index, with_display)
    local html, err, css = Moonsync.section_html(epub_path, section_index, with_display)
    if not html then return nil, err end
    return Moon.blocks_tagged_from_html(html, with_display, css)
end

-- 全书字数与各章起始偏移 —— 写回时 `:%` 需要"整本书百分比"。
--
-- 这是一次**全量遍历**(1222 章的书约几秒),所以结果按书缓存进 G_reader_settings,
-- 之后读写都即刻命中。缓存键带上文件大小与修改时间,书换了就自动失效。
function Moonsync.book_metrics(epub_path)
    local stamp = ""
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and type(lfs.attributes) == "function" then
        local ok_a, attr = pcall(lfs.attributes, epub_path)
        if ok_a and type(attr) == "table" then
            stamp = string.format("|%s|%s", tostring(attr.size), tostring(attr.modification))
        end
    end
    local cache_key = "inkbridge_moon_metrics:" .. tostring(epub_path) .. stamp
    if G_reader_settings then
        local cached = G_reader_settings:readSetting(cache_key)
        if type(cached) == "table" and type(cached.total) == "number"
                and cached.text_version == 2 and type(cached.starts) == "table" and cached.total > 0 then
            return cached, true
        end
    end

    local ok_req, Archiver = pcall(require, "ffi/archiver")
    if not ok_req or type(Archiver) ~= "table" or not Archiver.Reader then return nil end
    local arc = Archiver.Reader:new()
    local ok_open, opened = pcall(function() return arc:open(epub_path) end)
    if not ok_open or not opened then return nil end
    local function close() pcall(function() arc:close() end) end

    local spine, base, err = spine_of(arc)
    if not spine then close(); return nil, err end

    local starts, total = {}, 0
    for i = 1, #spine do
        starts[i] = total
        local href = spine[i]
        local key = (base ~= "") and (base .. "/" .. href) or href
        local html = extract_any(arc, key, href)
        if type(html) == "string" then
            local blocks = Moon.blocks_from_html(html)
            for j = 1, #blocks do total = total + Moon.utf8_len(blocks[j]) end
        end
    end
    starts[#spine + 1] = total
    close()
    if total <= 0 then return nil, "全书字数为 0，读不出正文" end

    local metrics = { total = total, starts = starts, text_version = 2 }
    if G_reader_settings then G_reader_settings:saveSetting(cache_key, metrics) end
    return metrics, false
end

-- *N 是导航阅读单元，不是原始 spine 下标；单元可以覆盖多个源文件。
-- 缓存模型版本必须更新，不能继续使用旧的固定封面偏移结果。
local function metrics_key(epub_path)
    local stamp = ""
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and lfs and type(lfs.attributes) == "function" then
        local ok_a, attr = pcall(lfs.attributes, epub_path)
        if ok_a and type(attr) == "table" then
            stamp = string.format("|%s|%s", tostring(attr.size), tostring(attr.modification))
        end
    end
    return "inkbridge_moon_coordinate_metrics:" .. tostring(epub_path) .. stamp
end

local function cached_metrics(cache_key)
    if G_reader_settings then
        local cached = G_reader_settings:readSetting(cache_key)
        if type(cached) == "table" and type(cached.total) == "number"
                and type(cached.starts) == "table" and type(cached.html_to_item) == "table"
                and type(cached.item_count) == "number"
                and cached.coordinate_version == 3 and type(cached.units) == "table"
                and type(cached.raw_to_unit) == "table" and cached.total > 0 then
            return cached
        end
    end
end

function Moonsync.moon_book_metrics(epub_path, job)
    local cache_key = metrics_key(epub_path)
    local cached = cached_metrics(cache_key)
    if cached then return cached, true end

    local ok_req, Archiver = pcall(require, "ffi/archiver")
    if not ok_req or type(Archiver) ~= "table" or not Archiver.Reader then return nil end
    local arc = Archiver.Reader:new()
    local ok_open, opened = pcall(function() return arc:open(epub_path) end)
    local function close()
        if job then job.close = nil end
        pcall(function() arc:close() end)
    end
    if not ok_open or not opened then close(); return nil end
    if job then job.close = close end

    local _, base, err, spine_all, navigation = spine_of(arc)
    if not spine_all then close(); return nil, err end
    if job and job.clock() >= job.slice_end then coroutine.yield() end
    local units, uerr = moon_units(arc, base, spine_all, navigation)
    if not units then close(); return nil, uerr end

    local starts, html_to_item, total = {}, {}, 0
    local html_index = 0
    for i = 1, #spine_all do
        -- 只在章节之间暂停，不持有上一章的 HTML 和分块表。
        if job and (job.clock() >= job.slice_end or i % 32 == 0) then coroutine.yield() end
        starts[i] = total
        local href = spine_all[i]
        if Moon.is_html_href(href) then
            html_index = html_index + 1
            html_to_item[html_index] = i
            local key = (base ~= "") and (base .. "/" .. href) or href
            local html = extract_any(arc, key, href)
            if type(html) ~= "string" then close(); return nil, "无法读取 EPUB 正文章节" end
            local blocks = Moon.blocks_from_html(html)
            for j = 1, #blocks do total = total + Moon.utf8_len(blocks[j]) end
        end
    end
    starts[#spine_all + 1] = total
    close()
    if job and metrics_key(epub_path) ~= cache_key then return nil, "统计期间原书已变化" end
    if total <= 0 then return nil, "全书字数为 0，读不出正文" end

    local raw_to_unit = {}
    for u, unit in ipairs(units) do
        for raw = unit.first, unit.last do raw_to_unit[raw] = u end
    end

    local metrics = {
        total = total,
        starts = starts,
        html_to_item = html_to_item,
        item_count = #spine_all,
        coordinate_version = 3,
        units = units,
        raw_to_unit = raw_to_unit,
    }
    if G_reader_settings then G_reader_settings:saveSetting(cache_key, metrics) end
    return metrics, false
end

-- 老 Kindle 没有 MemAvailable；扣除共享内存后粗估可回收的文件缓存。
local function memory_low()
    local f = io.open("/proc/meminfo", "r")
    if not f then return false end
    local text = f:read(4096) or ""
    f:close()
    local m = {}
    for k, v in text:gmatch("(%a+):%s*(%d+)") do m[k] = tonumber(v) end
    local available = m.MemAvailable
    if not available and m.MemFree and m.Cached then
        available = m.MemFree + math.max(0, m.Cached + (m.Buffers or 0) - (m.Shmem or 0))
    end
    return available and available < 45 * 1024
end

-- 读写共用一份完整统计。只给无缓存的 EPUB 调度，单次最多挂一个回调。
local scanning
function Moonsync.prepare_metrics(file, active, done, notify)
    local epoch = Life.epoch
    if not Life.active(epoch) then return end
    if type(file) ~= "string" or file:lower():sub(-5) ~= ".epub" or not UIManager.scheduleIn then
        return done()
    end
    local key = metrics_key(file)
    if cached_metrics(key) then return done() end
    -- 用户在预览加载中点选该条时，面板已关闭。先释放过期任务再让导入接手。
    if scanning then
        local previous = scanning
        local ok, current = pcall(previous.active)
        if not ok or not current then previous.cancel() end
        if scanning then return done("正在统计 EPUB 正文，请稍后重试") end
    end
    local ok_socket, socket = pcall(require, "socket")
    local clock = ok_socket and socket.gettime or os.time
    local start = clock()
    local job = { clock = clock, check_at = start, active = active }
    local co = coroutine.create(function() return Moonsync.moon_book_metrics(file, job) end)
    scanning = job
    local function finish(err)
        if scanning ~= job then return end
        scanning = nil
        Life.forget(job.cancel)
        if job.close then job.close() end
        if not Life.active(epoch) then return end
        if not pcall(done, err, true) then show("墨桥：统计后的进度处理失败，请重新核对位置。") end
    end
    local function step()
        if scanning ~= job then return end
        local ok, current = pcall(active)
        if not Life.active(epoch) or not ok or not current then return finish("已取消正文统计") end
        local t = clock()
        if t - start >= 90 then return finish("正文统计超时") end
        if t >= job.check_at then
            if memory_low() then return finish("可用内存不足，已停止统计") end
            if metrics_key(file) ~= key then return finish("统计期间原书已变化") end
            job.check_at = t + 0.5
        end
        if notify and t - start >= 1 then
            notify = false
            pcall(show, "墨桥：正在统计本书正文，请稍候。位置变化时将取消本次静读天下同步。")
        end
        job.slice_end = t + 0.035
        local resumed, result, err = coroutine.resume(co)
        if not resumed then return finish("无法统计本书正文") end
        if coroutine.status(co) == "dead" then
            if not result then return finish(err or "无法统计本书正文") end
            return finish()
        end
        if not pcall(UIManager.scheduleIn, UIManager, 0.015, step) then
            return finish("无法继续调度正文统计")
        end
    end
    job.cancel = function()
        UIManager:unschedule(step)
        finish("已取消正文统计")
    end
    Life.watch(job.cancel)
    step()
    return job.cancel
end

-- 阅读器关闭、换书或切换同步目标后，旧回调不再读写进度。
function Moonsync.prepare_document(plugin, done, notify)
    local owner = plugin._inkbridge_original_plugin or plugin
    local doc = plugin.ui and plugin.ui.document
    local file = doc and doc.file
    local dir, server = Moonsync.get_dir(), {}
    for k, v in pairs(plugin.server or {}) do server[k] = v end
    local function active()
        if owner._close_upload_started or not owner.ui or owner.ui.document ~= doc or not doc
                or doc.file ~= file or dir ~= Moonsync.get_dir() or not owner.server then return false end
        for k, v in pairs(server) do if owner.server[k] ~= v then return false end end
        for k, v in pairs(owner.server) do if server[k] ~= v then return false end end
        return true
    end
    Moonsync.prepare_metrics(file, active, done, notify)
end

-- HTML 章节映射到 Moon+ 单元，并返回被合并的前置源文件字符数。
-- 导入、方向提示和写回共用映射，不假设整个 EPUB 有一个固定偏移。
local function html_to_moon_section(metrics, raw_section)
    local raw = tonumber(raw_section)
    if not metrics or not raw or raw < 0 or raw ~= math.floor(raw) then return nil end
    local item = metrics.html_to_item[raw + 1]
    local u = item and metrics.raw_to_unit[item]
    if not u then return nil end
    local unit = metrics.units[u]
    return u - 1, metrics.starts[item] - metrics.starts[unit.first], unit.first == unit.last
end

local function moon_unit(metrics, moon_section)
    local moon = tonumber(moon_section)
    if not moon or moon < 0 or moon ~= math.floor(moon) then return nil end
    return metrics.units[moon + 1]
end

-- 把 Moon+ 的 (阅读单元序号, 单元内显示偏移) 换成整本书正文字符坐标，
-- 再按该坐标提取原文锚点。spine 只用于解释 .po 的源坐标；不会映射成
-- KOReader 的 DocFragment，也不会用章节号筛 KOReader 的全文搜索结果。
-- 返回 { character_offset, total, character_percent, snippet } 或 nil + 原因。
function Moonsync.position_from_po(epub_path, po)
    if type(po) ~= "table" then return nil, "进度记录无效" end
    local star, hash = tonumber(po.star), tonumber(po.hash)
    if not star or star < 0 or star ~= math.floor(star)
            or not hash or hash < 0 or hash ~= math.floor(hash) then
        return nil, "静读天下的章节或字符偏移无效"
    end

    if Txt.is_txt(epub_path) then
        local profile, perr = Moonsync.get_txt_profile()
        if not profile then return nil, perr end
        local model, terr = Txt.read(epub_path)
        if not model then return nil, terr end
        return Txt.position(model, po, Moonsync.SNIPPET_LEN, 0.2, profile)
    end
    local metrics, merr = Moonsync.moon_book_metrics(epub_path)
    if not metrics then return nil, merr or "无法统计本书正文字符" end
    local unit = moon_unit(metrics, star)
    if unit == nil then
        return nil, string.format("静读天下章节序号 %d 超出本书范围（共 %d 个内容单元）",
                                  star, #metrics.units)
    end

    local start_at, end_at = metrics.starts[unit.first], metrics.starts[unit.last + 1]
    -- 单文件先还原显示偏移再查正文范围，章末的合法 # 可能大于紧凑正文长度。
    -- 合并单元尚无跨文件分隔样本，保留原来的半开区间，不能跳到相邻单元。
    local single = unit.first == unit.last
    local target_index = unit.first
    while target_index < unit.last and start_at + hash >= metrics.starts[target_index + 1] do
        target_index = target_index + 1
    end

    local html_index = metrics.html_to_item
    local html_section
    for i = 1, #html_index do
        if html_index[i] == target_index then html_section = i - 1; break end
    end
    if html_section == nil then return nil, "目标字符所在 spine 项没有可读正文" end
    local tagged, berr = Moonsync.section_blocks_tagged(epub_path, html_section, single)
    if not tagged then return nil, berr or "读不出目标正文" end
    local offset, block, off = hash
    if tagged.layout then offset, block, off = Moon.display_position(tagged.layout, hash) end
    if not offset or offset >= end_at - start_at then
        return nil, string.format("章内字符偏移 %d 超出对应内容单元长度 %d 或不在字符边界",
            hash, tagged.layout and tagged.layout.last or end_at - start_at)
    end
    local character_offset = start_at + offset
    local character_percent = character_offset / metrics.total
    local po_pct = tonumber(po.pct)
    if po_pct and math.abs(character_percent * 100 - po_pct) > Moonsync.PCT_TOLERANCE then
        return nil, string.format(
            "静读天下百分比与本书字符坐标差异过大（记录 %.1f%%，正文约 %.1f%%）",
            po_pct, character_percent * 100)
    end
    local snippet, skip
    if tagged.layout then
        if not block then return nil, "标题后没有可核对的正文" end
        if block.chars < 6 then
            -- 搜索整个短段，重复时仍由唯一命中守卫拒绝。
            snippet, skip = block.value, off > 0 and off or nil
        else
            snippet, skip = Moon.snippet_in_blocks({ block.value }, off, Moonsync.SNIPPET_LEN)
        end
    else
        local blocks, block_tags = {}, {}
        for i, b in ipairs(tagged) do blocks[i], block_tags[i] = b.text, b.tag end
        local in_section = character_offset - metrics.starts[target_index]
        snippet, skip = Moon.snippet_in_blocks(blocks, in_section, Moonsync.SNIPPET_LEN, block_tags)
    end
    if not snippet then return nil, "目标字符附近没有足够的正文可供核对" end

    return {
        character_offset = character_offset,
        total = metrics.total,
        character_percent = character_percent,
        snippet = snippet,
        anchor_skip = skip,
    }
end

-- 与墨桥上传使用同一个阅读位置。分页跳转后 getXPointer() 只返回页首，
-- getLastProgress() 才是用户刚采用的那一行；翻页后 KOReader 会自行更新。
local function epub_pointer(ui)
    local doc, rolling = ui.document, ui.rolling
    if rolling and type(rolling.getLastProgress) == "function" then
        local xp = rolling:getLastProgress()
        if type(xp) == "string" and xp ~= "" then
            if type(doc.isXPointerInDocument) ~= "function" or not doc:isXPointerInDocument(xp) then return nil end
            if ui.view and ui.view.view_mode == "page" and type(doc.getVisiblePageCount) == "function"
                    and doc:getVisiblePageCount() == 1 and doc:getPageFromXPointer(xp) ~= doc:getCurrentPage() then
                return nil
            end
            return xp
        end
    end
    return doc:getXPointer()
end

local function epub_offsets(tagged, pos, node_text)
    if tagged.layout then return Moon.display_offsets(tagged.layout, pos, node_text) end
    local hash, err, kind = Moon.offset_from_tagged(tagged, pos.p_index, pos.text_offset)
    return hash, hash or err, kind
end

-- 本机当前位置的 (章节序号 0 基, 章内字符偏移)。算不出返回 nil。
-- 用途只有一个:给导入确认框加一句"远端比本机更早/更晚"的方向提示。
-- 它**不参与定位** —— 算不出来也不该挡住导入,所以这里失败一律返回 nil 而不是报错。
function Moonsync.local_position(plugin, cached_only)
    local doc = plugin and plugin.ui and plugin.ui.document
    if not doc or type(doc.file) ~= "string" or type(doc.getXPointer) ~= "function" then
        return nil
    end
    if Txt.is_txt(doc.file) then
        local ok_xp, xp = pcall(doc.getXPointer, doc)
        if not ok_xp or type(xp) ~= "string" or xp == "" then return nil end
        local profile = Moonsync.get_txt_profile()
        if not profile then return nil end
        local model = Txt.read(doc.file)
        return model and Txt.document_position(model, doc, profile) or nil
    end

    local ok_xp, xp = pcall(epub_pointer, plugin.ui)
    if not ok_xp then return nil end
    local pos = Moon.parse_xpointer(xp)
    if not pos then return nil end

    if cached_only and not cached_metrics(metrics_key(doc.file)) then return nil end
    local metrics = Moonsync.moon_book_metrics(doc.file)
    local moon_section, prefix, single = html_to_moon_section(metrics, pos.section)
    if moon_section == nil then return nil end

    local tagged = Moonsync.section_blocks_tagged(doc.file, pos.section, single)
    if not tagged then return nil end

    local heading_text
    if pos.heading then
        local ok, text = pcall(doc.getTextFromXPointer, doc, xp)
        if ok then heading_text = text end
    end
    local compact, hash, kind, gap_start, unit_start = epub_offsets(tagged, pos, heading_text)
    if not compact then
        -- 无法核实的标题、图片等不提供段内偏移。
        -- 这时**只报章节、不报偏移**(hash 为 nil):章节能可靠比较,
        -- 而同章内硬塞一个 0 会给出方向相反的错误提示。
        if kind == "nop" then return { section = moon_section } end
        return nil
    end

    return { section = moon_section, hash = prefix + hash, gap_start = gap_start, unit_start = unit_start }
end

-- 只接受确实对应同一段首的旧显示坐标，不能按距离吞掉上一段末字。
local function same_start(remote, at, display, gap_start, unit_start)
    return (at or 0) == 0 and remote < display and ((remote == 0 and unit_start ~= nil)
        or (gap_start and remote >= gap_start))
end

-- 比较远端与本机位置,给出一句人话方向提示(纯函数,便于测试)。
--
-- 分页时相差几个字也可能跨页，所以确认跳转前先提示方向。
--
-- 刻意写得很短:它会被并进确认框第一行的括号里,长了自己就成了噪音。
--
-- remote / local 都是 { section = 章节序号(0 基), hash = 章内字符偏移 }。
function Moonsync.describe_direction(remote, local_pos)
    if type(remote) ~= "table" or type(local_pos) ~= "table" then return nil end
    local rs, ls = tonumber(remote.section), tonumber(local_pos.section)
    if not (rs and ls) then return nil end

    -- 阅读单元可以包含封面、合并章节，序号不能直接报成书里的章号。
    if rs < ls then return "比本机更早" end
    if rs > ls then return "比本机更晚" end

    -- 同章内必须知道双方偏移才敢下结论,否则宁可不说话
    local rh, lh = tonumber(remote.hash), tonumber(local_pos.hash)
    if not (rh and lh) then return nil end

    local d = rh - lh
    if d == 0 or same_start(rh, remote.at, lh, local_pos.gap_start, local_pos.unit_start) then
        return "与本机位置相同"
    elseif d < 0 then
        return string.format("比本机早 %d 字，会往回退", -d)
    end
    return string.format("比本机晚 %d 字，是前进", d)
end

-- 只把阻塞的网络调用交给子进程。正文核对、设置和备份仍由父进程串行完成。
local network_threads = setmetatable({}, {__mode="k"})
local function with_network(plugin, work, done, writing)
    local epoch = Life.epoch
    if not Life.active(epoch) then return end
    local background = require("inkbridge_background")
    if not background.supported(plugin) then return done(pcall(work)) end
    local owner = plugin._inkbridge_original_plugin or plugin
    local doc = plugin.ui and plugin.ui.document
    local dir = Moonsync.get_dir()
    local server = plugin.server
    local original = {}
    for k,v in pairs(server or {}) do original[k]=v end
    local function valid()
        if not doc or not plugin.ui or plugin.ui.document~=doc or owner._close_upload_started
                or not server or plugin.server~=server or Moonsync.get_dir()~=dir
                or (plugin._target_valid and not plugin._target_valid()) then return false end
        for k,v in pairs(original) do if server[k]~=v then return false end end
        for k,v in pairs(server) do if original[k]~=v then return false end end
        return not writing or Moonsync.auto_enabled()
    end
    local co=coroutine.create(work)
    network_threads[co]=true
    local pointer_ok,pointer=pcall(epub_pointer,plugin.ui)
    local calls=0
    local function resume(...)
        if not valid() then return done(false,"书籍或配置已变化") end
        if writing and pointer_ok and pointer then
            local current_ok,current=pcall(epub_pointer,plugin.ui)
            if not current_ok or pointer~=current then return done(false,"阅读位置已变化") end
        end
        local ok,result,err=coroutine.resume(co,...)
        if not ok or coroutine.status(co)=="dead" then return done(ok,result,err) end
        calls=calls+1
        if calls>4 or type(result)~="function" then return done(false,"请求次数超限") end
        background.run(plugin,result,function(success,response)
            if not Life.active(epoch) then return end
            if not success then return done(false,response) end
            resume(response)
        end,valid,10)
    end
    resume()
end

-- 主流程:取回 .po → 解析 → 取章节正文 → 截锚点 → 复用已有跳转确认流程
-- opts.already_confirmed = true 表示调用方(如"打开书时自动核对")已经问过用户了,
-- 这里直接跳,不再弹第二个确认框。
function Moonsync.import_from_moon(plugin, opts)
    local plat = Moonsync.get_platform()
    local current_doc = plugin and plugin.ui and plugin.ui.document
    if opts and opts.expected_book_id then
        local current_id = current_doc and require("inkbridge_state").book_id(current_doc.file, plugin.ui)
        if current_id ~= opts.expected_book_id then
            show("墨桥：当前书籍已变化，已取消旧的静读天下跳转。")
            return
        end
    end
    local old_ok, old_xp = pcall(epub_pointer, plugin and plugin.ui)
    with_network(plugin,function() return Moonsync.fetch_po(plugin,opts and opts.filename) end,function(ok,body,ferr)
        if not ok then show("墨桥：读取静读天下进度已中止。") return end
        local position_ok,position=pcall(epub_pointer,plugin and plugin.ui)
        if current_doc~=(plugin and plugin.ui and plugin.ui.document) or (old_ok and old_xp and (not position_ok or position~=old_xp)) then
            show("墨桥：阅读位置已变化，已取消跳转。") return
        end
        Moonsync._import_body(plugin,opts,plat,body,ferr)
    end)
end

function Moonsync._import_body(plugin,opts,plat,body,ferr)
    if not body then
        show("墨桥：没能取到" .. plat.name .. "的进度文件。\n" .. tostring(ferr)
            .. "\n目录：" .. Moonsync.get_dir())
        return
    end

    local po, perr = Moon.parse(body)
    if not po then
        show("墨桥：静读天下的进度文件格式不认识（" .. tostring(perr) .. "）。")
        return
    end

    local doc = plugin.ui.document
    local book_id = require("inkbridge_state").book_id(doc.file, plugin.ui)
    if type(book_id) ~= "string" or #book_id ~= 32 or book_id:find("[^%x]") then
        show("墨桥：无法确认当前书籍身份，已停止跳转。")
        return
    end
    local old_ok, old_xp = pcall(epub_pointer, plugin.ui)
    Moonsync.prepare_document(plugin, function(err, scanned)
        if err then show("墨桥：" .. err) return end
        if scanned then
            local ok, xp = pcall(epub_pointer, plugin.ui)
            if not old_ok or not old_xp or not ok or xp ~= old_xp or plugin.ui.document ~= doc
                    or require("inkbridge_state").book_id(doc.file, plugin.ui) ~= book_id then
                show("墨桥：统计期间阅读位置或书籍已变化，已取消跳转。")
                return
            end
        end
        Moonsync._jump_from_po(plugin, opts, doc, book_id, po)
    end, true)
end

function Moonsync._jump_from_po(plugin, opts, doc, book_id, po)
    local epoch = Life.epoch
    local background=require("inkbridge_background")
    if background.supported(plugin) then
        local ok,xp=pcall(epub_pointer,plugin.ui)
        local function valid()
            return Life.active(epoch) and plugin.ui and plugin.ui.document==doc and not plugin._close_upload_started
                and (not plugin._target_valid or plugin._target_valid())
        end
        return background.run(plugin,function() return Moonsync.position_from_po(doc.file,po) end,
            function(success,location,err)
                if not valid() then return end
                local current_ok,current=pcall(epub_pointer,plugin.ui)
                if not ok or not xp or not current_ok or current~=xp then
                    show("墨桥：阅读位置已变化，已取消跳转。") return
                end
                if not success then show("墨桥：正文核对中止，已保留原位置。") return end
                Moonsync._apply_location(plugin,opts,book_id,location,err)
            end,valid,30)
    end
    return Moonsync._apply_location(plugin,opts,book_id,Moonsync.position_from_po(doc.file, po))
end

function Moonsync._apply_location(plugin,opts,book_id,location,lerr)
    if not location then
        show("墨桥：静读天下的位置无法可靠还原（" .. tostring(lerr) .. "）。")
        return
    end

    -- 章节和章内偏移只负责还原 Moon+ 原文中的整书字符坐标。
    -- KOReader 侧必须全文唯一命中；章节映射和百分比都不得替代正文验证。
    local function jump()
      local ok_jump, jerr = pcall(function()
        WebDAV.confirm_jump(plugin, {
            book_id           = book_id,
            text_anchor       = location.snippet,
            anchor_skip       = location.anchor_skip,
            character_percent = location.character_percent,
            require_unique_text = true,
            device_label      = "静读天下",
            home_note         = location.anchor_note,
        }, { already_confirmed = location.anchor_note ~= nil or (opts and opts.already_confirmed),
            on_applied = opts and opts.on_applied })
      end)
      if not ok_jump then
        show("墨桥：跳转失败（" .. tostring(jerr) .. "）。")
      end
    end
    if location.anchor_note then
        UIManager:show(ConfirmBox:new{
            text = location.anchor_note .. "\n\n是否定位到前一段？",
            ok_text = "退到前段", cancel_text = "取消", ok_callback = jump,
        })
    else
        jump()
    end
end

-- ── 反向写回:KOReader → 静读天下 ──────────────────────────────────────────
--
-- 与读取方向相反,这里会**覆盖**静读天下里这本书的真实进度,所以规矩更严:
--   1) 换算不出位置就报错,绝不"猜一个";
--   2) 覆盖前用 KOReader 自己报回的文字做一次自检;
--   3) 覆盖前把云端原值备份到本地插件目录;
--   4) 写完回读校验,确认云端真的是我们写下去的那一行。

-- 历史缓存保留作已有 Moon+ 同步样本的守卫，不能再把它作为写回来源。
-- 首字段实际是 deviceRandomID：照抄手机标识会被同一手机当作自己上传而忽略。
Moonsync.REF_SETTING = "inkbridge_moon_book_ref"
Moonsync.WRITER_SETTING = "inkbridge_moon_writer_ref"
Moonsync.BACKUP_SUBDIR = "moon_backup"

function Moonsync.get_writer_ref(plugin)
    local ref = G_reader_settings and G_reader_settings:readSetting(Moonsync.WRITER_SETTING)
    if type(ref) == "string" and ref:match("^0%d+$") then return ref end
    local id = plugin and plugin.device_id
    if type(id) ~= "string" or id == "" then
        id = G_reader_settings and G_reader_settings:readSetting("inkbridge_device_id")
    end
    local digits = type(id) == "string" and id:gsub("%D", "") or ""
    if digits == "" then digits = tostring(os.time()) .. tostring(math.random(100000, 999999)) end
    -- Moon+ 按字符串比较来源；0 前缀与其时间戳式 ID 区分，并兼容旧 .po 数字解析器。
    ref = "0" .. digits
    if G_reader_settings then G_reader_settings:saveSetting(Moonsync.WRITER_SETTING, ref) end
    return ref
end

function Moonsync.get_book_ref()
    if not G_reader_settings then return nil end
    local v = G_reader_settings:readSetting(Moonsync.REF_SETTING)
    return (type(v) == "string" and v ~= "") and v or nil
end

function Moonsync.learn_book_ref(book_ref)
    if G_reader_settings and type(book_ref) == "string" and book_ref ~= "" then
        G_reader_settings:saveSetting(Moonsync.REF_SETTING, book_ref)
    end
end

-- 发一个 WebDAV 请求(method 为 "GET" 或 "PUT")。
-- .po 是单行文本。限制单次阻塞和响应体，在每个分块及返回时核对耗时。
-- DNS、响应头和阻塞中的底层读取无法由 sink 中断。
local PO_BLOCK, PO_TOTAL, PO_BYTES = 4, 6, 64 * 1024
-- 成功 → 状态码, 状态文本, 响应体, nil
-- 传输层失败 → nil, nil, nil, 原因          (不抛异常)
local function request_sync(server, url, method, body, conditions)
    local ok_http, http       = pcall(require, "socket.http")
    local ok_sock, socket     = pcall(require, "socket")
    local ok_ltn12, ltn12     = pcall(require, "ltn12")
    local ok_util, socketutil = pcall(require, "socketutil")
    if not (ok_http and ok_sock and ok_ltn12) then return nil, nil, nil, "本机缺少网络模块" end

    local clock = socket.gettime or os.time
    local deadline = clock() + PO_TOTAL
    local sink, bytes, rejected = {}, 0, nil
    local req = {
        url      = url,
        method   = method,
        user     = server.username,
        password = server.password,
        redirect = false,
    }
    req.sink = function(chunk)
        if clock() >= deadline then rejected = "timeout" end
        if chunk and #chunk > PO_BYTES - bytes then rejected = "进度响应超过 64 KiB" end
        if rejected then return nil, rejected end
        if chunk and #chunk > 0 then
            bytes = bytes + #chunk
            if method == "GET" then sink[#sink + 1] = chunk end
        end
        return 1
    end
    if method ~= "GET" then
        req.source  = ltn12.source.string(body or "")
        -- 显式给长度:luasocket 对字符串 source 不一定会自己补,
        -- 而 WebDAV 的 PUT 少了 Content-Length 会被服务器拒。
        req.headers = {
            ["Content-Type"]   = "text/plain; charset=utf-8",
            ["Content-Length"] = tostring(#(body or "")),
        }
        for key, value in pairs(conditions or {}) do req.headers[key] = value end
    end

    local host = require("inkbridge_ipv6").host(url)
    if host then
        req.headers = req.headers or {}
        req.headers.Host = host
    end
    if ok_util and socketutil then
        socketutil:set_timeout(PO_BLOCK, PO_TOTAL)
    end
    local ok, transferred, code, hdrs, status = pcall(http.request, req)
    if ok_util and socketutil then socketutil:reset_timeout() end
    if rejected or clock() >= deadline then return nil, nil, nil, rejected or "timeout" end
    if not ok or not transferred then return nil, nil, nil, tostring(ok and code or transferred) end

    -- 第 5 个返回值是响应头 —— 静读天下 .po 的 Last-Modified 要用它
    -- (那是**服务器时间**,可以跨设备比较;.po 内容里没有时间戳)。
    return tonumber(code), tostring(status or ""),
           (method == "GET") and table.concat(sink) or "", nil, hdrs
end

function Moonsync.request(server,url,method,body,conditions)
    if not network_threads[coroutine.running()] then return request_sync(server,url,method,body,conditions) end
    local response=coroutine.yield(function()
        local code,status,data,err,headers=request_sync(server,url,method,body,conditions)
        return {code=code,status=status,data=data,err=err,etag=headers and (headers.etag or headers.ETag)}
    end)
    return response.code,response.status,response.data,response.err,{etag=response.etag}
end

-- 新备份放设置目录，避免插件替换或手动覆盖安装时丢失。
function Moonsync.backup_po(plugin, filename, old_body)
    local ok_ds, storage = pcall(require, "datastorage")
    local ok_base, base = pcall(function() return storage:getSettingsDir() end)
    if not ok_ds or not ok_base or type(base) ~= "string" or base == "" then
        return nil, "拿不到 KOReader 设置目录"
    end
    if type(filename) ~= "string" or filename == "" or filename:find("[/\\%c]")
            or filename == "." or filename == ".." then return nil, "备份文件名无效" end
    if type(old_body) ~= "string" or old_body == "" then return nil, "没有可备份的内容" end

    local dir = base .. "/inkbridge/" .. Moonsync.BACKUP_SUBDIR
    local ok_util, util = pcall(require, "util")
    local ok_dir, made, make_err = pcall(function() return util.makePath(dir) end)
    if not ok_util or not ok_dir or not made then
        return nil, "创建备份目录失败：" .. tostring(make_err or made)
    end

    -- 不自动删除用户可用来恢复的原件。只枚举有限个目录项，不逐份读内容。
    if #old_body > PO_BYTES then return nil,"原进度超过 64 KiB" end
    local checked,full = pcall(function()
        local iter, handle = require("libs/libkoreader-lfs").dir(dir)
        local count = 0
        for name in iter, handle do
            if name ~= "." and name ~= ".." then count = count + 1 end
            if count >= 512 then handle:close(); return true end
        end
        return false
    end)
    if not checked then return nil,"无法检查备份目录" end
    if full then return nil,"备份目录已满，请先移出旧备份：" .. dir end
    local stem = string.format("%s/%s.%s", dir, filename, os.date("%Y%m%d-%H%M%S"))
    local path, suffix = stem .. ".bak", 1
    while suffix <= 512 do
        local existing, check_err, code = io.open(path, "rb")
        if not existing then
            if code == 2 then break end -- 只有 ENOENT 能证明该名称尚未占用。
            return nil, "无法检查已有备份：" .. tostring(check_err)
        end
        existing:close()
        path = stem .. "-" .. suffix .. ".bak"
        suffix = suffix + 1
    end
    if suffix > 512 then return nil,"备份名称已占用" end
    local ok, err = require("inkbridge_fileio").write(path, old_body)
    if not ok then return nil, "写入备份文件失败：" .. tostring(err) end
    return path
end

-- 真正执行:备份 → PUT → 回读校验。
--
-- opts.silent = true 时不弹窗(供「上传进度」顺手调用,结果由调用方拼进它自己的提示里),
-- 但**失败也照样返回**给调用方,绝不静默吞掉。
-- 返回 是否校验通过, 一句话结果(给用户看)。
function Moonsync._do_push(plugin, job, opts)
    local silent = opts and opts.silent
    local server = plugin and plugin.server
    local function refuse(reason)
        local brief = "写入失败（静读天下：" .. reason .. "）"
        if not silent then show("墨桥：" .. brief .. "，云端未被改动。") end
        return false, brief
    end
    local file = plugin and plugin.ui and plugin.ui.document and plugin.ui.document.file
    local filename = type(file) == "string" and Moon.po_filename(file)
    if type(job) ~= "table" or type(server) ~= "table" or server.type ~= "webdav"
            or not filename or job.filename ~= filename
            or job.url ~= Moon.build_url(server.address, server.url, Moonsync.get_dir(), filename) then
        return refuse("目标路径与当前书不一致")
    end
    if not job.old_body and (not job.create_missing or job.format == "txt") then
        return refuse("没有已核对的原云端进度")
    end
    local ok_get, code_get, _, current_body, get_err, headers = pcall(Moonsync.request, server, job.url, "GET")
    local conditions
    if job.old_body then
        if not ok_get or code_get ~= 200 or current_body ~= job.old_body then
            return refuse("原云端进度已变化或无法重新核对：" .. tostring(get_err or code_get))
        end
        local etag = type(headers) == "table" and (headers.etag or headers.ETag)
        if not WebDAV.strong_etag(etag) then return refuse("服务器未提供强 ETag，无法安全覆盖") end
        conditions = { ["If-Match"] = etag }
    else
        if not ok_get or code_get ~= 404 then return refuse("无法确认目标仍不存在") end
        conditions = { ["If-None-Match"] = "*" }
    end
    local where = string.format("阅读单元序号 %d，单元内偏移 %d", job.section, job.hash)
    local short_where = job.pct and string.format("正文约 %.1f%%", job.pct) or "EPUB"
    if job.format == "txt" then
        where = string.format("TXT 整书字符偏移 %d", job.hash)
        short_where = "TXT " .. job.pct_note
    end

    local backup_path, backup_error
    if job.old_body then
        local ok, path, err = pcall(Moonsync.backup_po, plugin, job.filename, job.old_body)
        if ok then backup_path, backup_error = path, err end
    end
    if (job.old_body or job.format == "txt") and not backup_path then
        local brief = (job.format == "txt" and "TXT" or "静读天下") .. " 未写入：原云端进度备份失败"
        if backup_error then brief=brief .. "（" .. tostring(backup_error) .. "）" end
        if not silent then show("墨桥：" .. brief .. "，云端未改动。") end
        return false, brief
    end
    local backup_tail = backup_path and ("\n备份：" .. backup_path) or ""

    local function request(method, body)
        local ok, code, status, result, err = pcall(Moonsync.request, server, job.url, method, body,
            method == "PUT" and conditions or nil)
        if not ok then return nil, nil, nil, "请求异常，请重新读取云端确认状态" end
        return code, status, result, err
    end
    local code, status, _, err = request("PUT", job.body)
    if not code then
        local brief = "写入失败（静读天下：" .. tostring(err) .. "）"
        if not silent then
            show("墨桥：" .. brief .. "\n请重新读取云端确认状态。" .. backup_tail)
        end
        return false, brief
    end
    if code < 200 or code > 299 then
        local brief = string.format("写入失败（静读天下：服务器返回 %s）", tostring(code))
        if not silent then
            show("墨桥：" .. brief .. "\n云端内容未被改动。" .. backup_tail)
        end
        return false, brief
    end

    -- 回读必须 HTTP 200 且正文一致，不能把错误响应正文当成校验成功。
    local verify_code, _, body = request("GET")
    if verify_code ~= 200 then body = nil end
    if type(body) == "string" then body = body:gsub("[\r\n]+$", "") end

    local verified = (type(body) == "string" and body == job.body)
    local verdict, brief
    if verified then
        verdict = "回读校验：一致 ✓"
        brief   = "已同步给静读天下（" .. short_where .. "）"
    elseif type(body) == "string" then
        verdict = "回读校验：**不一致**，云端现在是 " .. body
        brief   = "静读天下已写入，但回读不一致"
    else
        verdict = "回读校验：取不回来"
        brief   = "静读天下已写入，但回读失败"
    end

    if not silent then
        show("墨桥：已写入静读天下。\n" .. where .. "\n" .. verdict
            .. "\n内容：" .. job.body .. backup_tail)
    end
    return verified, brief
end

-- ── 顺手写回:上传进度时自动执行 ──────────────────────────────────────────
--
-- 为什么默认开启:上传进度本身就是在声明"我这边是最新的",顺手把 .po 一并写了,
-- 静读天下就自然跟上,用户不必再多点一次按键。
-- 但它毕竟是**覆盖另一台设备状态**的动作,所以留了开关(菜单里可关)。

Moonsync.AUTO_SETTING = "inkbridge_moon_auto_push"

function Moonsync.auto_enabled()
    if not G_reader_settings then return true end
    local v = G_reader_settings:readSetting(Moonsync.AUTO_SETTING)
    if v == nil then return true end          -- 默认开启
    return v and true or false
end

function Moonsync.set_auto(on)
    if G_reader_settings then
        G_reader_settings:saveSetting(Moonsync.AUTO_SETTING, on and true or false)
    end
end

-- 算出要写入的内容。**不做任何界面动作**,这样上传流程也能直接调用。
--
-- 返回 job 表;或 nil + 人话原因 + 类别:
--   "skip"  = 这次本来就不适用(没开书 / 停在标题上 / 格式不支持),不必打扰用户
--   "error" = 该让用户知道的问题
function Moonsync.build_txt_push_job(plugin)
    local doc = plugin.ui.document
    local profile, configerr = Moonsync.get_txt_profile()
    if not profile then return nil, configerr, "error" end
    local model, merr = Txt.read(doc.file)
    if not model then return nil, merr, "error" end
    local pos, perr = Txt.document_position(model, doc, profile)
    if not pos then return nil, perr, "error" end
    -- TXT 必须先有 Moon+ 实际生成的同书记录；不借其他书的样本创建未知坐标模型。
    local old_body, ferr = Moonsync.fetch_po(plugin)
    local old = old_body and Moon.parse(old_body)
    if not old then return nil, "TXT 写回前无法读取有效原进度（" .. tostring(ferr or "格式无效") .. "）", "error" end
    local old_pos, oerr = Txt.position(model, old, Moonsync.SNIPPET_LEN, 0.2, profile)
    if not old_pos then return nil, "TXT 原云端坐标无法核对（" .. tostring(oerr) .. "）", "error" end
    local pct = pos.hash / pos.total * 100
    local filename = Moon.po_filename(doc.file)
    return {
        url = Moon.build_url(plugin.server.address, plugin.server.url, Moonsync.get_dir(), filename),
        body = Moon.format(Moonsync.get_writer_ref(plugin), 0, pos.hash, pct, old.at),
        old_body = old_body,
        create_missing = false,
        old_line = old_body:gsub("[\r\n]+$", ""),
        filename = filename,
        section = 0,
        hash = pos.hash,
        checked = pos.checked,
        pct_note = string.format("%.2f%%（原文分块＋显示块内偏移）", pct),
        format = "txt",
    }
end

function Moonsync.build_push_job(plugin, entry)
    local doc = plugin and plugin.ui and plugin.ui.document
    if not doc or type(doc.file) ~= "string" then
        return nil, "当前没有打开的书", "skip"
    end
    local server = plugin and plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        return nil, "还没有设置 WebDAV 目标", "skip"
    end
    if type(doc.getXPointer) ~= "function" then
        return nil, "这本书的格式取不到阅读位置", "skip"
    end

    if entry and (entry.book_file ~= doc.file or not entry.book_id
            or require("inkbridge_state").book_id(doc.file, plugin.ui) ~= entry.book_id) then
        return nil, "上传期间书籍已变化", "error"
    end
    if Txt.is_txt(doc.file) then
        if network_threads[coroutine.running()] then
            -- TXT 整书解码和坐标往返可能较慢，只把只读准备阶段交给子进程。
            Moonsync.get_writer_ref(plugin)
            local prepared=coroutine.yield(function()
                local job,err,kind=Moonsync.build_txt_push_job(plugin)
                return {job=job,err=err,kind=kind}
            end)
            return prepared.job,prepared.err,prepared.kind
        end
        return Moonsync.build_txt_push_job(plugin)
    end

    local ok_xp, xp = pcall(epub_pointer, plugin.ui)
    if not ok_xp or not xp then return nil, "无法核对当前阅读位置", "error" end
    if entry and entry.xpointer ~= xp then
        return nil, "上传期间阅读位置已变化", "error"
    end
    local pos, perr = Moon.parse_xpointer(xp)
    if not pos then
        return nil, "读不出当前阅读位置（" .. tostring(perr) .. "）", "error"
    end

    -- 先映射到导航阅读单元；章内偏移还要加上同单元前置文件的字符数。
    local moon_metrics, moon_merr = Moonsync.moon_book_metrics(doc.file)
    if not moon_metrics then
        return nil, "无法读取本书的静读天下章节映射（" .. tostring(moon_merr or "未知原因") .. "）", "error"
    end
    local moon_section, unit_prefix, single = html_to_moon_section(moon_metrics, pos.section)
    if moon_section == nil then
        return nil, "当前页无法可靠对应静读天下阅读单元", "skip"
    end

    local tagged, berr = Moonsync.section_blocks_tagged(doc.file, pos.section, single)
    if not tagged then
        return nil, "读不出本机这本书的对应章节（" .. tostring(berr) .. "）", "error"
    end

    local ok_txt, here = pcall(doc.getTextFromXPointer, doc, xp)
    local readable = ok_txt and type(here) == "string" and here ~= ""
    local hash, display, okind, gap_start, unit_start = epub_offsets(tagged, pos, readable and here or nil)
    if not hash then
        return nil, "当前阅读位置无法对应正文段落（" .. tostring(display) .. "）",
                    (okind == "nop") and "skip" or "error"
    end

    -- 显示坐标已比对完整文本节点；其他结构沿用紧凑正文片段核对。
    local checked = "未做（本机没提供该接口）"
    if tagged.layout then
        if not readable then return nil, "写入前无法核对当前段落", "error" end
        checked = "已通过"
    elseif readable then
        local texts = {}
        for i, b in ipairs(tagged) do texts[i] = b.text end
        local idx, off = Moon.locate(texts, hash)
        local probe = idx and Moon.compact(Moon.utf8_sub(texts[idx], off + 1, 8)) or ""
        if probe ~= "" and not Moon.compact(here):find(probe, 1, true) then
            return nil, "写入前自检未通过 —— 本机该位置读到的文字与章节正文对不上"
                .. "（两台设备上的书可能不是同一个版本）", "error"
        end
        checked = "已通过"
    end

    -- 沿用 @ 并备份原值；仍要求已有同步样本，但写回必须标识为本机而非手机来源。
    local old_body, fetch_err, fetch_code = Moonsync.fetch_po(plugin)
    local old = old_body and Moon.parse(old_body) or nil
    if (old_body and not old) or (not old_body and fetch_code ~= 404) then
        return nil, "写回前无法读取有效原进度（" .. tostring(fetch_err or "格式无效") .. "）", "error"
    end
    local book_ref = (old and old.book_ref) or Moonsync.get_book_ref()
    if not book_ref then
        return nil, "尚无可核对的静读天下同步样本"
            .. "（请先在静读天下里同步一次任意一本书）", "error"
    end
    Moonsync.learn_book_ref(book_ref)
    local at = old and old.at or 0
    if pos.heading and at ~= 0 then return nil, "无法确认分块内的章首位置", "skip" end
    -- 段前空行、短标题和跨行标题的章首都可能对应同一正文起点。
    if old and old.star == moon_section and same_start(old.hash, at, display, gap_start, unit_start) then
        display = old.hash
        if display == 0 and unit_start then hash = unit_start end
    end

    -- 百分比仍按紧凑正文计算，复用已读的全书统计，不再二次遍历 EPUB。
    local raw = moon_metrics.html_to_item[pos.section + 1]
    local pct = (moon_metrics.starts[raw] + hash) / moon_metrics.total * 100
    local pct_note = string.format("%.2f%%（按全书字符数算）", pct)

    local filename = Moon.po_filename(doc.file)
    return {
        url         = Moon.build_url(server.address, server.url, Moonsync.get_dir(), filename),
        body        = Moon.format(Moonsync.get_writer_ref(plugin), moon_section, unit_prefix + display, pct, at),
        old_body    = old_body,
        create_missing = not old_body and fetch_code == 404 or nil,
        old_line    = old_body and (old_body:gsub("[\r\n]+$", "")) or nil,
        filename    = filename,
        section     = moon_section,
        hash        = unit_prefix + display,
        p_index     = pos.p_index,
        text_offset = pos.text_offset,
        checked     = checked,
        pct         = pct,
        pct_note    = pct_note,
    }
end

-- 顺手写回:上传进度成功后调用。返回一句话给调用方拼进它自己的提示;
-- 返回 nil 表示"这次不适用",连提示都不必加。**不抛异常、不影响上传结果**。
function Moonsync.auto_push(plugin, entry)
    if not Moonsync.auto_enabled() then return nil end

    local ok, job, err, kind = pcall(Moonsync.build_push_job, plugin, entry)
    if not ok then
        return "静读天下未同步（内部错误：" .. tostring(job) .. "）"
    end
    if not job then
        if kind == "skip" then return nil end
        return "静读天下未同步（" .. tostring(err) .. "）"
    end

    local _, brief = Moonsync._do_push(plugin, job, { silent = true })
    return brief
end

function Moonsync.push_after_upload(plugin,entry,done)
    if not Moonsync.auto_enabled() then return done() end
    with_network(plugin,function() return Moonsync.auto_push(plugin,entry) end,function(ok,brief)
        if ok then done(brief) else done("静读天下同步中止，请重新核对云端进度。",true) end
    end,true)
end

-- 这里**没有**"手动写回"这个菜单动作。
--
-- 曾经有一个 Moonsync.push_to_moon(弹确认框,让用户看清会覆盖什么再写),但它没有
-- 任何入口 —— 「上传时自动写入静读天下」这个开关(默认开)已经把这件事做掉了,
-- 再加一个手动按钮等于给同一个动作两条路,用户还得猜哪条才是对的。
-- 留着不用的导出函数只会让下一个读代码的人以为它还能被点到,所以整个删掉。
-- 需要手动重写一次时:关掉再打开那个开关没有意义,直接重新「上传阅读进度」即可
-- (上传成功就会顺手写一次)。

-- ── 手动选进度文件 ────────────────────────────────────────────────────────
--
-- 为什么要它:自动推出来的名字是「本机文件名 + 扩展名」,而云端那份是**对面那个
-- 阅读器导书时**用的名字。两边不完全一致时(去掉了括号、换了标点、加了序号……)
-- 自动必然找不到 —— 这时唯一可靠的办法是让用户自己从目录里挑一份。
--
-- 为什么不用 KOReader 自带的文件选择器:
--   1. 它按"是不是能打开的文档类型"过滤,`.po` 不在白名单里,**默认根本看不见**;
--      要让它显示得全局打开 show_unsupported,那是写给设置文件的开关 ——
--      为一个功能去改用户的全局偏好、还得记得还原,不值当;
--   2. 云端模式下它的 onMenuSelect 被云存储插件接管成"上传/下载",要另做手脚;
--   3. 它列目录会**下载**文件(吃网盘下载额度),而我们只需要文件名。
-- 于是自己列目录 + 自己弹一个列表:只读元数据、不耗额度、扩展名由我们说了算。
--
-- 回调 (files, err):files 是 { { name=, modified= }, ... },按时间从新到旧。
function Moonsync.list_progress_files(plugin, callback)
    local plat = Moonsync.get_platform()
    local server = plugin and plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then
        callback(nil, "还没有设置 WebDAV 目标")
        return
    end
    -- 扩展名为空的平台:**一个文件都不认**,而不是"全都让你选" ——
    -- 选错了会把一本电子书当进度文件读进来。
    if type(plat.ext) ~= "string" or plat.ext == "" then
        callback(nil, Moonsync.platform_reason(plat, false) .. "，所以没有可列的文件")
        return
    end

    local epoch = Life.epoch
    WebDAV.list_folder(plugin, Moon.build_folder(server.url, Moonsync.get_dir()),
                       function(ok, items, err)
        if not Life.active(epoch) then return end
        if not ok or type(items) ~= "table" then
            callback(nil, "读取目录失败（" .. tostring(err) .. "）")
            return
        end
        local files = {}
        for _, item in ipairs(items) do
            if type(item.text) == "string" and Moonsync.is_progress_file(item.text, plat) then
                files[#files + 1] = { name = item.text,
                                      modified = tonumber(item.modification) }
            end
        end
        table.sort(files, function(a, b)
            local am, bm = a.modified or 0, b.modified or 0
            if am == bm then return a.name < b.name end
            return am > bm
        end)
        callback(files)
    end)
end

-- 让用户手动敲一个文件名(目录里认不出来 / 文件不在这个目录 / 名字太怪)。
function Moonsync._ask_po_name(plugin, callback)
    local plat = Moonsync.get_platform()
    local doc  = plugin and plugin.ui and plugin.ui.document
    local guess = doc and doc.file and Moon.po_filename(doc.file) or ""
    local dialog
    dialog = InputDialog:new{
        title = "进度文件名",
        description = "填「" .. plat.name .. "」在同步目录里的文件名。\n目录："
            .. Moonsync.get_dir(),
        input = guess,
        buttons = {{
            { text = "取消", callback = function() UIManager:close(dialog) end },
            { text = "确定", is_enter_default = true, callback = function()
                local name = dialog:getInputText() or ""
                name = name:gsub("^%s+", ""):gsub("%s+$", "")
                UIManager:close(dialog)
                if name == "" then return end
                callback(name)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 弹出"挑一个进度文件"的列表;选中后把**文件名**回调出去。
-- 总是给一条「手动输入文件名」:目录列表拿不到时(没网/权限/目录不对),
-- 这是唯一的出路,不能因为列表为空就把整条路堵死。
function Moonsync.pick_po(plugin, callback)
    if type(callback) ~= "function" then return end
    local plat = Moonsync.get_platform()

    Moonsync.list_progress_files(plugin, function(files, err)
        if not files then
            show("墨桥：" .. tostring(err) .. "\n目录：" .. Moonsync.get_dir())
            return
        end

        local dialog
        local buttons = {}
        for _, f in ipairs(files) do
            local when = Moonsync.format_time(f.modified)
            buttons[#buttons + 1] = { {
                text = when and (f.name .. "（" .. when .. "）") or f.name,
                callback = function()
                    UIManager:close(dialog)
                    callback(f.name)
                end,
            } }
        end
        buttons[#buttons + 1] = { {
            text = "手动输入文件名…",
            callback = function()
                UIManager:close(dialog)
                Moonsync._ask_po_name(plugin, callback)
            end,
        } }
        buttons[#buttons + 1] = { {
            text = "取消",
            callback = function() UIManager:close(dialog) end,
        } }

        dialog = ButtonDialog:new{
            title = "选择进度文件 · " .. plat.name
                .. (plat.ext and ("（只列 " .. plat.ext .. "）") or ""),
            buttons = buttons,
        }
        UIManager:show(dialog)
        if #files == 0 then
            -- 列表为空时把"为什么空"说清楚,而不是只弹一个只有取消的框
            show("墨桥：这个目录里没有 " .. tostring(plat.ext) .. " 文件。\n"
                .. Moonsync.get_dir())
        end
    end)
end

-- 用**指定文件名**导入(手动选文件走这条)。
function Moonsync.import_named(plugin, filename, opts)
    if type(filename) ~= "string" or filename == "" then return end
    local o = { filename = filename }
    for k, v in pairs(opts or {}) do o[k] = v end
    Moonsync.import_from_moon(plugin, o)
end

-- ── 给下载列表用:只看一眼 .po,不弹任何界面 ───────────────────────────────

-- 取回静读天下的 .po 并附上**服务器时间**,然后回调:
--   { po = <解析结果>, url = ..., filename = ..., modified = <Unix 秒或 nil> }
-- 取不到(书没在静读天下里 / 没网 / 目录不对)就回调 nil —— 由调用方决定怎么显示。
function Moonsync.peek_po(plugin, callback)
    if type(callback) ~= "function" then return end
    local doc = plugin and plugin.ui and plugin.ui.document
    if not doc or type(doc.file) ~= "string" then callback(nil); return end
    local server = plugin and plugin.server
    if type(server) ~= "table" or server.type ~= "webdav" then callback(nil); return end
    local filename = Moon.po_filename(doc.file)
    if not filename then callback(nil); return end

    local url = Moon.build_url(server.address, server.url, Moonsync.get_dir(), filename)
    with_network(plugin,function()
        local code, _, body = Moonsync.request(server,url,"GET")
        return code,body
    end,function(success,code,body)
        if not success then callback(nil); return end
        Moonsync._peek_body(plugin,callback,server,filename,url,code,body)
    end)
end

function Moonsync._peek_body(plugin,callback,server,filename,url,code,body)
    if not code or tonumber(code) ~= 200 or type(body) ~= "string" or body == "" then
        callback(nil); return
    end
    local po = Moon.parse(body)
    if not po then callback(nil); return end

    -- 时间从**目录列表**里取(服务器时间,Unix 秒)—— 和 KO 记录时间戳同一套机制。
    -- 之前去解析 HTTP 的 Last-Modified 响应头,真机上取不到,所以换掉。
    local epoch = Life.epoch
    WebDAV.list_folder(plugin, Moon.build_folder(server.url, Moonsync.get_dir()),
                       function(ok, items)
        if not Life.active(epoch) then return end
        local modified
        if ok and type(items) == "table" then
            for _, item in ipairs(items) do
                if item.text == filename then
                    local t = tonumber(item.modification)
                    -- provider 的时间戳有个**已知偏差**:它用
                    -- datetime.stringRFC1123ToSeconds 把服务器给的 GMT 字符串当**本地时间**
                    -- 解释,于是东八区下会少 8 小时。KO 记录内部只用它排序(全体同偏差,
                    -- 不影响相对次序),但我们**要显示给人看**,必须补回本地相对 UTC 的偏移。
                    if t then
                        local off = os.difftime(os.time(), os.time(os.date("!*t")))
                        t = t + (tonumber(off) or 0)
                    end
                    modified = t
                    break
                end
            end
        end
        callback({ po = po, url = url, filename = filename, modified = modified })
    end)
end

-- 服务器时间(Unix 秒) → 「10-07 19:24」。纯函数,便于测试。
function Moonsync.format_time(seconds)
    local s = tonumber(seconds)
    if not s then return nil end
    return os.date("%m-%d %H:%M", s)
end

-- 下载列表里那一行怎么写(纯函数,便于测试)。
--
-- **刻意不写"第 N 章"**:`*` 是 spine 序号(0 基),不是书里的章号 ——
-- 本书 spine 556 实际是「第五百五十一章 包围」。写成"第 557 章"会让人以为跳错了,
-- 其实跳得很准。所以这里用**百分比 + 方向**:
--   百分比:与排版无关、跨版本也能比;
--   方向  :比本机更早还是更晚 —— 回头看旧章节时,靠它判断值不值得跳。
-- 例:「静读天下 · 62.0% · 比本机晚 449 字，是前进 · 3 分钟前」。
function Moonsync.peek_label(peek, now, local_pos)
    if type(peek) ~= "table" or type(peek.po) ~= "table" then
        return "静读天下：无数据"
    end
    local parts = { "静读天下" }

    -- 时间放最前面:用户最想知道的是"这条记录什么时候生成的"。
    -- 绝对时间 + 相对时间都给 —— 前者回答"什么时候",后者回答"新不新"。
    if peek.modified then
        local abs = Moonsync.format_time(peek.modified)
        local ago = now and WebDAV.human_age(now - peek.modified) or nil
        if abs and ago then
            parts[#parts + 1] = string.format("%s（%s）", abs, ago)
        elseif abs then
            parts[#parts + 1] = abs
        end
    end

    local pct = tonumber(peek.po.pct)
    if pct then parts[#parts + 1] = string.format("%.1f%%", pct) end

    if local_pos then
        local dir = Moonsync.describe_direction(
            { section = peek.po.star, hash = peek.po.hash, at = peek.po.at }, local_pos)
        if dir then parts[#parts + 1] = dir end
    end

    return table.concat(parts, " · ")
end

return Moonsync
