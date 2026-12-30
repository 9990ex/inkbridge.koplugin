-- ============================================================================
-- tests/moonsync_spec.lua — 墨桥 × 静读天下「同步模块」回归测试
--
-- 这一层在真机上要联网、要打开 EPUB,没法直接跑,所以依赖全部打桩:
--   * ffi/archiver    → 一个两章的假归档(验证 spine 解析、章节读取、全书字数统计)
--   * socket/ltn12    → 假 HTTP,记录请求表并回放响应(验证 PUT 的构造)
--   * G_reader_settings → 内存设置表
--
-- 重点一:**能不能加载**。上次就是漏了这类检查,把一个语法错误提交并打包了出去。
-- 重点二:写回流程的四个关口 —— 换算、自检、备份、回读校验。
--
-- 运行: luajit tests/moonsync_spec.lua   (在仓库根目录执行)
-- ============================================================================

dofile("tests/material_business_stub.lua")
local script_path = arg and arg[0] or "tests/moonsync_spec.lua"
local script_dir  = script_path:match("^(.*)[/\\][^/\\]*$") or "."
local PLUGIN_DIR  = script_dir .. "/../inkbridge.koplugin"
package.path = PLUGIN_DIR .. "/?.lua;" .. package.path

local passed, failed = 0, 0
local function check(label, cond, detail)
    if cond then passed = passed + 1; print("    PASS  " .. label)
    else failed = failed + 1
        print(string.format("    FAIL  %s%s", label, detail and ("  -> " .. tostring(detail)) or "")) end
end
local function eq(label, got, want)
    check(label, got == want, string.format("得到 %s，期望 %s", tostring(got), tostring(want)))
end

-- ── 打桩 ───────────────────────────────────────────────────────────────────
local shown = {}
local last_request = nil
local http_reply = nil          -- 每个用例可换：function(req) -> 与 socket.http.request 同返回值
local list_folder_reply = nil   -- 每个用例可换：peek_po 取服务器时间时走的目录列表
local list_folder_calls = {}
local settings = {}
local default_po = "1234567890123*0@0#0:0%"
package.preload["datastorage"] = function()
    return { getSettingsDir = function() return (os.getenv("TEMP") or "/tmp") .. "/ib-moonsync-settings" end }
end

_G.G_reader_settings = {
    readSetting = function(_, k) return settings[k] end,
    saveSetting = function(_, k, v) settings[k] = v end,
    delSetting  = function(_, k) settings[k] = nil end,
    has         = function(_, k) return settings[k] ~= nil end,
}

package.preload["ui/uimanager"] = function()
    return { show = function(_, w) shown[#shown + 1] = w end,
             close = function() end, nextTick = function(f) f() end }
end
package.preload["ui/widget/infomessage"] = function() return { new = function(_, o) return o or {} end } end
package.preload["ui/widget/confirmbox"]  = function() return { new = function(_, o) return o or {} end } end
-- 手动选进度文件用到的两个对话框。做成"可观测"的:把最后弹出的内容记下来,
-- 测试才能验证"只列了 .po""列表为空时也留了手动输入这条出路"。
local last_buttondialog = nil
local last_inputdialog  = nil
package.preload["ui/widget/buttondialog"] = function()
    return { new = function(_, o) last_buttondialog = o; return o or {} end }
end
package.preload["ui/widget/inputdialog"] = function()
    return { new = function(_, o)
        o = o or {}
        o.onShowKeyboard = function() end
        o.getInputText  = function() return o._typing end
        last_inputdialog = o
        return o
    end }
end
-- 真正的 inkbridge_webdav 会拉进一大堆 KOReader 模块,这里只用它做跳转,桩掉即可
-- 真正的 inkbridge_webdav 会拉进一大堆 KOReader 模块,这里只用它做跳转,桩掉即可。
-- human_age 给一份等价实现:真机上是 WebDAV.human_age,它本身在 webdav_spec 里有测试;
-- 这里要验的是 peek_label 的**拼装**,不是时间格式化。
package.preload["inkbridge_webdav"] = function()
    return { strong_etag = function(etag)
        return type(etag) == "string" and etag:sub(1, 1) == '"' and etag:sub(-1) == '"'
            and #etag >= 2 and not etag:sub(2, -2):find('[%c" ]')
    end,
    human_age = function(s)
        if not s or s < 0 then return "未知" end
        if s < 60 then return "刚刚" end
        local m = math.floor(s / 60)
        if m < 60 then return tostring(m) .. " 分钟前" end
        local h = math.floor(m / 60)
        if h < 24 then return tostring(h) .. " 小时前" end
        return tostring(math.floor(h / 24)) .. " 天前"
    end,
    -- peek_po 只用它取**服务器时间**。真实现(只读 PROPFIND,不耗网盘下载额度)的
    -- 控制流由 webdav_spec 覆盖;这边只需要一个可编排的桩。
    list_folder = function(_, folder, cb)
        list_folder_calls[#list_folder_calls + 1] = folder
        local reply = list_folder_reply
        if type(reply) == "function" then reply(cb); return end
        if type(reply) ~= "table" then cb(false, nil, "stub: 未编排"); return end
        cb(reply.ok, reply.items, reply.err)
    end }
end
package.preload["inkbridge_state"] = function()
    return { book_id = function() return string.rep("a", 32) end }
end

local is_windows = package.config:sub(1, 1) == "\\"
package.preload["ffi/util"] = function()
    return { makePath = function(dir)
        local cmd = is_windows and ('mkdir "' .. dir .. '" 2>nul') or ('mkdir -p "' .. dir .. '"')
        os.execute(cmd)
    end }
end
package.preload["util"] = function()
    return { makePath = function(dir)
        local a, b, c = os.execute(is_windows and ('mkdir "' .. dir .. '" 2>nul') or ('mkdir -p "' .. dir .. '"'))
        return a == 0 or a == true, tostring(b or c)
    end }
end

-- 假归档:两章。第 1 章 = 标题「第一章」(3) + 两段(各 5);
-- 第 2 章 = 一段(8)。全书 21 字。
local CH1 = '<body><h1>第一章</h1><p>一二三四五</p><p>六七八九十</p></body>'
local CH2 = '<body><p>甲乙丙丁戊己庚辛</p></body>'
local COVER = '<body><div><img src="cover.jpg"/></div></body>'
local OPF = '<package><manifest>'
    .. '<item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/>'
    .. '<item id="img" href="Images/cover.jpg" media-type="image/jpeg"/>'
    .. '<item id="c2" href="Text/c2.xhtml" media-type="application/xhtml+xml"/>'
    .. '</manifest><spine><itemref idref="c1"/><itemref idref="img"/>'
    .. '<itemref idref="c2"/></spine></package>'
local OPF_WITH_COVER = '<package><guide><reference type="cover" href="Text/cover.xhtml"/>'
    .. '</guide><manifest>'
    .. '<item id="cover" href="Text/cover.xhtml" media-type="application/xhtml+xml"/>'
    .. '<item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/>'
    .. '<item id="c2" href="Text/c2.xhtml" media-type="application/xhtml+xml"/>'
    .. '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>'
    .. '</manifest><spine><itemref idref="cover"/><itemref idref="c1"/>'
    .. '<itemref idref="c2"/></spine></package>'
local GAP = '<body><p>前后合并正文</p></body>' -- 6 字
local OPF_GAP = OPF_WITH_COVER:gsub('<item id="ncx"',
    '<item id="gap" href="Text/gap.xhtml" media-type="application/xhtml+xml"/><item id="ncx"')
    :gsub('<itemref idref="c2"/>', '<itemref idref="gap"/><itemref idref="c2"/>')
local function ncx(hrefs)
    local entries = {}
    for i, href in ipairs(hrefs) do
        entries[i] = '<navPoint><navLabel><text>章节</text></navLabel><content src="' .. href .. '"/></navPoint>'
    end
    return '<ncx><navMap>' .. table.concat(entries) .. '</navMap>'
        .. '<pageList><pageTarget><content src="Text/ignored.xhtml"/></pageTarget></pageList></ncx>'
end
local OPF_DUAL_NAV = OPF_GAP:gsub('</manifest>',
    '<item id="nav" href="Nav/toc.xhtml" properties="nav" media-type="application/xhtml+xml"/></manifest>')
local NAV_ALL = '<html><nav epub:type="landmarks"><a href="ignored.xhtml">忽略</a></nav>'
    .. '<nav epub:type="toc"><ol><li><a href="../Text/cover.xhtml">封面</a>'
    .. '<ol><li><a href = "../Text/c%31.xhtml">一</a></li>'
    .. '<li><a href="../Text/gap.xhtml">补页</a></li>'
    .. '<li><a href="../Text/c2.xhtml">二</a></li></ol></li></ol></nav>'
    .. '<nav epub:type="page-list"><a href="ignored.xhtml">忽略</a></nav></html>'
local paragraph_css = '.copy {margin-bottom:1em}'
local css_reads = 0
local NAV_FIXTURES = {
    ["fake-cover.epub"] = { opf = OPF_WITH_COVER, toc = ncx({ "Text/c1.xhtml", "Text/c2.xhtml" }) },
    ["fake-gap.epub"] = { opf = OPF_GAP, toc = ncx({ "Text/cover.xhtml", "Text/c1.xhtml", "Text/c2.xhtml" }) },
    ["fake-fragment.epub"] = { opf = OPF_GAP, toc = ncx({ "Text/c1.xhtml#a", "Text/c1.xhtml#b" }) },
    ["fake-reverse.epub"] = { opf = OPF_GAP, toc = ncx({ "Text/c2.xhtml", "Text/c1.xhtml" }) },
    ["fake-missing-nav.epub"] = { opf = OPF_GAP },
    ["fake-front.epub"] = { opf = OPF_GAP, toc = ncx({ "Text/gap.xhtml", "Text/c2.xhtml" }) },
    ["fake-tail.epub"] = { opf = OPF_GAP, toc = ncx({ "Text/cover.xhtml", "Text/c1.xhtml" }) },
    ["fake-single.epub"] = { opf = OPF_GAP, toc = ncx({ "Text/c2.xhtml" }) },
    ["fake-dual-nav.epub"] = { opf = OPF_DUAL_NAV,
        toc = ncx({ "Text/cover.xhtml", "Text/c1.xhtml", "Text/c2.xhtml" }), nav = NAV_ALL },
    ["fake-short-nav.epub"] = { opf = OPF_DUAL_NAV,
        toc = ncx({ "Text/cover.xhtml", "Text/c1.xhtml", "Text/c2.xhtml" }),
        nav = '<html><nav epub:type="toc"><a href="../Text/c1.xhtml">一</a>'
            .. '<a href="../Text/c2.xhtml">二</a></nav></html>' },
}

package.preload["ffi/archiver"] = function()
    return {
        Reader = {
            new = function()
                local opened_path
                return {
                    entries = { ['OEBPS/css/page.css']={size=#paragraph_css}, ['OEBPS/css/large.css']={size=65537} },
                    open = function(_, path) opened_path = path; return true end,
                    iterate = function()
                        local entries
                        if opened_path == "fake-cover.epub" then
                            entries = {
                                { path = "mimetype" }, { path = "OEBPS/content.opf" },
                                { path = "OEBPS/Text/cover.xhtml" }, { path = "OEBPS/Text/c1.xhtml" },
                                { path = "OEBPS/Text/c2.xhtml" },
                            }
                        else
                            entries = {
                                { path = "mimetype" }, { path = "OEBPS/content.opf" },
                                { path = "OEBPS/Text/c1.xhtml" }, { path = "OEBPS/Text/c2.xhtml" },
                            }
                        end
                        local i = 0
                        return function() i = i + 1; return entries[i] end
                    end,
                    extractToMemory = function(_, key)
                        if opened_path == 'style.epub' then
                            if key == 'OEBPS/css/page.css' then css_reads=css_reads+1;return paragraph_css end
                            if key == 'OEBPS/css/large.css' then css_reads=css_reads+100;return '' end
                            if key == 'OEBPS/Text/c1.xhtml' then
                                return '<head><link rel="stylesheet" href="../css/large.css"/><link href="../css/page.css" rel="stylesheet"/>'
                                    .. '<link rel="stylesheet" href="../css/page.css"/></head><body><h3>第一章湖畔校验</h3>'
                                    .. '<p class="copy">山川草木</p><p class="copy">远近高低</p></body>'
                            end
                        end
                        local fixture = NAV_FIXTURES[opened_path]
                        if fixture then
                            if key == "OEBPS/content.opf" then return fixture.opf end
                            if key == "OEBPS/toc.ncx" then return fixture.toc end
                            if key == "OEBPS/Nav/toc.xhtml" then return fixture.nav end
                            if key == "OEBPS/Text/cover.xhtml" then return COVER end
                            if key == "OEBPS/Text/gap.xhtml" then return GAP end
                            if key == "OEBPS/Text/c1.xhtml" and opened_path == "fake-gap.epub" then
                                return (CH1:gsub("</p><p>", ""))
                            end
                        end
                        if key == "OEBPS/content.opf" then
                            return opened_path == "fake-cover.epub" and OPF_WITH_COVER or OPF
                        end
                        if key == "OEBPS/Text/cover.xhtml" and opened_path == "fake-cover.epub" then
                            return COVER
                        end
                        if key == "OEBPS/Text/c1.xhtml" then
                            if opened_path == "heading.epub" then
                                return '<body><h1>第四章 湖畔手记</h1><p>日柳空海海夜田霞归岛潮渡。</p></body>'
                            end
                            if opened_path == "fake-short-lead.epub" then
                                return '<body><div><p>旅行家</p><img src="logo.png"/></div>'
                                    .. '<h2><span>第三部</span><br/><span>总 结</span></h2>'
                                    .. '<p>这是足够长且可以唯一搜索的正文首句。</p></body>'
                            end
                            return CH1
                        end
                        if key == "OEBPS/Text/c2.xhtml" then return CH2 end
                        return nil
                    end,
                    close = function() end,
                }
            end,
        },
    }
end

package.preload["socket"] = function()
    -- 真 luasocket 的 skip(n, ...) 会丢掉前 n 个返回值;这里有同样的语义,
    -- 否则会把 http.request 的 "1"(成功标志) 当成状态码。
    local unpack = table.unpack or unpack
    return { skip = function(n, ...)
        local t, out = { ... }, {}
        for i = n + 1, #t do out[#out + 1] = t[i] end
        return unpack(out)
    end }
end
package.preload["socket.http"] = function()
    return { request = function(req)
        last_request = req
        if http_reply then return http_reply(req) end
        if req.sink then req.sink(default_po) end
        return 1, 200, { etag = '"v1"' }, "HTTP/1.1 200 OK"
    end }
end
package.preload["ltn12"] = function()
    return {
        sink = { table = function(t)
            return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
        end },
        source = { string = function(s)
            local done = false
            return function() if done then return nil end done = true return s end
        end },
    }
end

local Moon = require("inkbridge_moon")
local MS   = dofile(PLUGIN_DIR .. "/inkbridge_moonsync.lua")
local function push_plugin(job, server)
    server = server or { type = "webdav", address = "https://dav", url = "Books" }
    job.filename = job.filename or "book.epub.po"
    job.url = Moon.build_url(server.address, server.url, MS.get_dir(), job.filename)
    return { path = os.getenv("TEMP") or "/tmp", server = server,
        ui = { document = { file = job.filename:gsub("%.po$", "") } } }
end

-- 后面的用例会把 MS.request 换成桩(模拟服务器超时/500/403)。**原始实现先留一份**:
-- 桩一旦忘了还原就会泄漏到后面的用例,表现为"我改的是 A,坏的却是 B"的假故障 ——
-- 这一节就真的踩到了(peek_po 拿到的正文是上一个用例的 PUT 内容)。
local REAL_REQUEST = MS.request

-- ── 模块加载 ───────────────────────────────────────────────────────────────
print("== 模块加载与导出 ==")
do
    check("moonsync 能加载(语法/依赖)", type(MS) == "table")
    for _, name in ipairs({ "get_dir", "set_dir", "fetch_po", "section_html", "section_blocks",
                            "section_blocks_tagged", "book_metrics", "moon_book_metrics",
                            "position_from_po", "get_book_ref",
                            "learn_book_ref", "request", "backup_po", "import_from_moon",
                            "_do_push", "build_push_job", "auto_push",
                            "auto_enabled", "set_auto", "local_position", "describe_direction",
                            "peek_po", "peek_label", "format_time",
                            "platform", "get_platform", "set_platform", "default_dir",
                            "is_progress_file", "list_progress_files", "pick_po", "import_named" }) do
        check("导出 " .. name, type(MS[name]) == "function")
    end
    -- 反向:删掉的东西不该再被导出(留着就是"还能点到"的错觉)
    eq("push_to_moon 已彻底删除", MS.push_to_moon, nil)
end

-- ── 目录设置 ───────────────────────────────────────────────────────────────
print("== 同步目录设置 ==")
do
    eq("默认目录", MS.get_dir(), "Apps/Books/.Moon+/Cache")
    MS.set_dir("  Apps/X/  ")
    eq("去空白与尾部斜杠后保存", settings["inkbridge_moon_dir"], "Apps/X")
    eq("读回也是规范化的", MS.get_dir(), "Apps/X")
    MS.set_dir("/Apps/X")
    eq("以 / 开头表示服务器根,必须保留", MS.get_dir(), "/Apps/X")
    MS.set_dir("")
    eq("空串回落到默认", MS.get_dir(), "Apps/Books/.Moon+/Cache")
end

-- ── 旧同步样本缓存与本机上传来源 ───────────────────────────────────────────
print("== 旧样本缓存（不再作为上传设备来源） ==")
do
    settings["inkbridge_moon_book_ref"] = nil
    eq("没学过时是 nil", MS.get_book_ref(), nil)
    MS.learn_book_ref("1234567890123")
    eq("学到后读得出", MS.get_book_ref(), "1234567890123")
    MS.learn_book_ref("")
    eq("空串不会覆盖已有值", MS.get_book_ref(), "1234567890123")
end

print("== Moon+ 上传来源必须区别于手机自己的 ID ==")
do
    local key = MS.WRITER_SETTING
    local saved, device = settings[key], settings.inkbridge_device_id
    settings[key] = nil
    eq("来源由KO设备标识生成", MS.get_writer_ref({device_id="1234-5678"}), "012345678")
    eq("来源已持久化", settings[key], "012345678")
    MS.learn_book_ref("1234567890456")
    eq("读取手机记录不污染本机来源", MS.get_writer_ref({device_id="different"}), "012345678")
    check("不冒用手机来源", MS.get_writer_ref() ~= "1234567890456")
    eq("数字来源仍可解析", Moon.parse(Moon.format(MS.get_writer_ref(),0,1,1,0)).book_ref,"012345678")
    settings[key] = "1234567890456"
    eq("非本机格式旧值不沿用", MS.get_writer_ref({device_id="9000-12"}),"0900012")
    settings[key], settings.inkbridge_device_id = nil, "2222-3333"
    eq("无plugin标识读取设备设置",MS.get_writer_ref(),"022223333")
    settings[key], settings.inkbridge_device_id = nil, nil
    local generated = MS.get_writer_ref()
    check("无设备名可生成数字来源",type(generated)=="string" and generated:match("^0%d+$") ~= nil)
    eq("生成后重复使用不变",MS.get_writer_ref(),generated)
    settings[key], settings.inkbridge_device_id = saved, device
    MS.learn_book_ref("1234567890123")
end

-- ── 章节读取(两章假归档) ─────────────────────────────────────────────────
print("== 章节读取 ==")
do
    local tagged = MS.section_blocks_tagged("fake.epub", 0)
    MS.section_blocks_tagged('style.epub',0,false)
    eq('统计时不提取样式', css_reads,0)
    local mapped = MS.section_blocks_tagged('style.epub',0,true)
    eq('相对路径样式只解压一次且跳过超限文件',css_reads,1)
    eq('外部样式命中两处单分隔',mapped.layout[3].first,13)
    eq('外部样式不改变紧凑长度',mapped.layout[3].compact,11)
    check("第 1 章读得出", tagged ~= nil)
    eq("第 1 章块数", #tagged, 3)
    eq("第 1 块是 h1", tagged[1].tag, "h1")
    eq("第 2 块是 p", tagged[2].tag, "p")
    eq("第 1 块文本", tagged[1].text, "第一章")

    local texts = MS.section_blocks("fake.epub", 0)
    eq("只要文本的版本块数一致", #texts, 3)
    eq("文本与标签版内容一致", table.concat(texts), "第一章" .. "一二三四五" .. "六七八九十")

    -- 反向换算接得上:(第 2 个 <p>, 段内 3) → 3 + 5 + 3 = 11
    eq("第 2 个 <p> 段内 3 → 11", Moon.offset_from_tagged(tagged, 2, 3), 11)

    local bad, err = MS.section_blocks_tagged("fake.epub", 99)
    eq("越界章节要拒绝", bad, nil)
    check("越界有原因", type(err) == "string" and err:find("超出本书范围", 1, true) ~= nil)
end

-- ── 全书字数与各章起始 ─────────────────────────────────────────────────────
print("== 全书字数统计(写回算 :% 用) ==")
do
    local m, cached = MS.book_metrics("fake.epub")
    check("统计得出", m ~= nil)
    eq("全书字数", m.total, 21)
    eq("第 1 章起始", m.starts[1], 0)
    eq("第 2 章起始", m.starts[2], 13)
    eq("末尾哨兵 = 总字数", m.starts[3], 21)
    eq("首次是现算的", cached, false)

    local m2, cached2 = MS.book_metrics("fake.epub")
    eq("第二次走缓存", cached2, true)
    eq("缓存值一致", m2.total, 21)
end

print("== Moon+ spine 坐标转整书 Unicode 字符坐标 ==")
do
    local all, cached = MS.moon_book_metrics("fake.epub")
    check("原始 spine 统计得出", all ~= nil)
    eq("保留非 HTML spine 槽位", all and all.item_count, 3)
    eq("非正文 spine 项不增加字符数", all and all.starts[2], 13)
    eq("非正文项后下一正文的起点", all and all.starts[3], 13)
    eq("末尾哨兵 = 总正文字符", all and all.starts[4], 21)
    eq("整书字符总数", all and all.total, 21)
    eq("首次是现算的", cached, false)

    local all_cached, cached_again = MS.moon_book_metrics("fake.epub")
    eq("字符坐标第二次走缓存", cached_again, true)
    eq("缓存 spine 数一致", all_cached and all_cached.item_count, 3)

    local pos, err = MS.position_from_po("fake.epub", { star = 2, hash = 2, pct = 71.4 })
    check("章节内坐标可换算", pos ~= nil, err)
    eq("全书字符坐标 = 前章 13 + 章内 2", pos and pos.character_offset, 15)
    eq("总正文字符数", pos and pos.total, 21)
    check("字符比例只作粗校验/展示", pos and math.abs(pos.character_percent - 15 / 21) < 0.000001)
    eq("锚点来自正确正文项", pos and pos.snippet, "丙丁戊己庚辛")

    local bad, bad_err = MS.position_from_po("fake.epub", { star = 2, hash = 8, pct = 71.4 })
    eq("章内偏移越界时拒绝", bad, nil)
    check("越界原因明确", type(bad_err) == "string" and bad_err:find("超出", 1, true) ~= nil)

    local mismatch, mismatch_err = MS.position_from_po("fake.epub", { star = 2, hash = 2, pct = 80 })
    eq("全书字符比例严重不符时拒绝", mismatch, nil)
    check("粗校验原因明确", type(mismatch_err) == "string"
        and mismatch_err:find("差异过大", 1, true) ~= nil)
end

-- ── 两本实书的最小结构反例：前置漏项 vs 中间漏项 ───────────────────────
print("== Moon+ 导航阅读单元映射 ==")
do
    local m = MS.moon_book_metrics("fake-cover.epub")
    check("带 guide 封面的书能统计", m ~= nil)
    eq("目录未收录首封面时补一个阅读单元", m and #m.units, 3)
    eq("首正文仍映射原始第二项", m and m.units[2].first, 2)

    -- 《示例书》型：导航未收封面，前置内容补为一个单元，正文无需平移。
    local pos, err = MS.position_from_po("fake-cover.epub", {
        star = 2, hash = 0, pct = 62,
    })
    check("保留前置单元后能还原位置", pos ~= nil, err)
    eq("*2 定位到原始 spine 的 c2", pos and pos.snippet, "甲乙丙丁戊己庚辛")

    local bad = MS.position_from_po("fake-cover.epub", { star = 3, hash = 0, pct = 100 })
    eq("映射后越界序号仍拒绝", bad, nil)

    local plain = MS.moon_book_metrics("fake.epub")
    eq("没有导航时保留原始 spine 口径", plain and #plain.units, 3)

    -- KOReader 的 c1 映射到 Moon+ 的 *1，导入、方向提示和写回共用映射。
    local server = { type = "webdav", address = "https://dav", url = "Books",
                     username = "u", password = "p" }
    local plugin = {
        server = server,
        ui = { document = {
            file = "fake-cover.epub",
            getXPointer = function() return "/body/DocFragment[2]/body/p[2]/text().3" end,
            getTextFromXPointer = function() return "六七八九十" end,
        } },
    }
    local job, jerr = MS.build_push_job(plugin)
    check("写回带封面书也能算出", job ~= nil, jerr)
    eq("写回时 c1 映射为 Moon+ 的 *1", job and job.section, 1)
    check("写回正文保留前置单元并计入两处分隔", job and job.body:find("*1@0#15:", 1, true) ~= nil,
          job and job.body)

    local local_pos = MS.local_position(plugin)
    eq("方向比较也换成 Moon+ 坐标", local_pos and local_pos.section, 1)

    -- 《诡秘之主》型：目录收了封面却漏掉中间一页；偏移只从漏项之后发生。
    local gap = MS.moon_book_metrics("fake-gap.epub")
    eq("中间漏项合并后共三个阅读单元", gap and #gap.units, 3)
    eq("中间页归前一个目录单元", gap and gap.units[2].last, 3)
    eq("后一正文映射回第四个原始项", gap and gap.units[3].first, 4)
    local before = MS.position_from_po("fake-gap.epub", { star = 1, hash = 3 })
    eq("漏项之前不偏移", before and before.snippet, "一二三四五六七八九十")
    local inside = MS.position_from_po("fake-gap.epub", { star = 1, hash = 15 })
    eq("合并单元偏移可落到漏收文件内", inside and inside.snippet, "前后合并正文")
    eq("合并单元还原正确全书字符", inside and inside.character_offset, 15)
    local after = MS.position_from_po("fake-gap.epub", { star = 2, hash = 2 })
    eq("漏项之后映射正确章节", after and after.snippet, "丙丁戊己庚辛")
    eq("后一单元全书字符包含漏项", after and after.character_offset, 21)
    eq("不得把偏移越界静默跳入下一单元", MS.position_from_po("fake-gap.epub", { star = 1, hash = 19 }), nil)

    plugin.ui.document.file = "fake-gap.epub"
    plugin.ui.document.getXPointer = function() return "/body/DocFragment[3]/body/p[1]/text().2" end
    plugin.ui.document.getTextFromXPointer = function() return "合并正文" end
    local merged_job, merged_err = MS.build_push_job(plugin)
    check("合并文件内仍可构建写回任务", merged_job ~= nil, merged_err)
    eq("合并文件写回前一个单元", merged_job and merged_job.section, 1)
    eq("写回偏移加上同单元前置文件字数", merged_job and merged_job.hash, 15)
    eq("写回百分比不能重复加前置文件", merged_job and Moon.parse(merged_job.body).pct, 55.6)
    local merged_local = MS.local_position(plugin)
    eq("方向比较的单元一致", merged_local and merged_local.section, 1)
    eq("方向比较的单元内偏移一致", merged_local and merged_local.hash, 15)

    local front = MS.moon_book_metrics("fake-front.epub")
    eq("多个前置漏项只补一个单元", front and #front.units, 3)
    eq("前置单元包含全部漏项", front and front.units[1].last, 2)
    local tail = MS.moon_book_metrics("fake-tail.epub")
    eq("末尾漏项并入最后单元", tail and tail.units[2].last, 4)
    local tail_pos = MS.position_from_po("fake-tail.epub", { star = 1, hash = 21 })
    eq("末尾合并项偏移也能导入", tail_pos and tail_pos.snippet, "丙丁戊己庚辛")
    local dual = MS.moon_book_metrics("fake-dual-nav.epub")
    eq("双导航选择条目较多的 EPUB3 目录", dual and #dual.units, 4)
    eq("EPUB3 嵌套目录按顺序读取并规范化路径", dual and dual.units[3].first, 3)
    local shorter = MS.moon_book_metrics("fake-short-nav.epub")
    eq("EPUB3 条目较少时沿用 NCX", shorter and #shorter.units, 3)
    eq("沿用 NCX 的中间合并仍存在", shorter and shorter.units[2].last, 3)
    for _, file in ipairs({ "fake-fragment.epub", "fake-reverse.epub", "fake-missing-nav.epub", "fake-single.epub" }) do
        local invalid, why = MS.moon_book_metrics(file)
        eq("不确定导航拒绝猜测 " .. file, invalid, nil)
        check("不确定导航有明确原因 " .. file, type(why) == "string" and #why > 0)
    end

    local key = "inkbridge_moon_coordinate_metrics:fake-gap.epub"
    settings[key] = { total = 27, starts = { 0 }, html_to_item = {}, item_count = 4, moon_spine_offset = 1 }
    local rebuilt, reused = MS.moon_book_metrics("fake-gap.epub")
    eq("旧封面偏移缓存必须重建", reused, false)
    eq("缓存记录新坐标模型版本", rebuilt and rebuilt.coordinate_version, 3)
    local stale = {}; for k, v in pairs(rebuilt) do stale[k] = v end
    stale.coordinate_version, stale.total = 2, 1
    settings[key] = stale
    local refreshed, reused_old = MS.moon_book_metrics("fake-gap.epub")
    check("旧分块模型缓存强制重算", reused_old == false and refreshed.total ~= 1)
    settings["inkbridge_moon_metrics:fake.epub"] = { total = 1, starts = { 0 } }
    local new_text, reused_text = MS.book_metrics("fake.epub")
    check("旧正文总字数缓存强制重算", reused_text == false and new_text.total == 21)
end

-- ── HTTP 请求构造 ──────────────────────────────────────────────────────────
do
    local pos, err = MS.position_from_po("fake-short-lead.epub", { star = 0, hash = 0 })
    check("短卷名加跨行标题的章首仍可还原", pos ~= nil, err)
    eq("章首兜底使用正文不拼跨行标题", pos and pos.snippet,
       "这是足够长且可以唯一搜索的正文首句。")
    eq("顺延锚点不篡改源字符坐标", pos and pos.character_offset, 0)
    local start = MS.position_from_po("fake.epub", { star = 0, hash = 0 })
    eq("短标题后首段不足六字也不能漏读", start and start.snippet, "一二三四五")
    local old_section = MS.section_blocks_tagged
    MS.section_blocks_tagged = function()
        return Moon.blocks_tagged_from_html('<h2>第一章<br/>湖畔手记</h2><p>短句。</p><p>其后才是更长的段落。</p>', true)
    end
    start = MS.position_from_po("fake.epub", { star = 0, hash = 0 })
    eq("跨行标题不能跳过首段", start and start.snippet, "短句。")
    MS.section_blocks_tagged = old_section
end
print("== HTTP 请求构造 ==")
do
    local server = { username = "u", password = "p" }
    local code, status, body = MS.request(server, "https://dav/x.po", "PUT", "LINE")
    eq("PUT 返回码", code, 200)
    eq("PUT 用的是 PUT", last_request.method, "PUT")
    eq("PUT 带了 Content-Length", last_request.headers["Content-Length"], "4")
    eq("PUT 带了 Content-Type", last_request.headers["Content-Type"], "text/plain; charset=utf-8")
    eq("PUT 带了用户名", last_request.user, "u")
    eq("PUT 带了密码", last_request.password, "p")
    check("PUT 仅检查响应上限，不返回响应正文", type(last_request.sink) == "function" and body == "")
    check("PUT 有 source", last_request.source ~= nil)

    last_request = nil
    local c2, s2, b2 = MS.request(server, "https://dav/x.po", "GET")
    eq("GET 返回码", c2, 200)
    eq("GET 收回了正文", b2, default_po)
    check("GET 没有 source", last_request.source == nil)
    check("GET 有 sink", last_request.sink ~= nil)
    MS.request(server, "https://dav/x.po", "PUT", "LINE", { ["If-Match"] = '"v1"' })
    eq("PUT发送条件头", last_request.headers["If-Match"], '"v1"')
    eq("请求不跟随重定向", last_request.redirect, false)
    local saved_reply = http_reply
    http_reply = function(req)
        if req.sink then req.sink(default_po) end
        return nil, "timeout"
    end
    eq("传输失败不得返回HTTP成功", MS.request(server, "https://dav/x.po", "GET"), nil)
    local plugin = { server = { type = "webdav", address = "https://dav", url = "Books" }, ui = { document = { file = "fake.epub" } } }
    eq("fetch_po部分正文后失败不返回记录", MS.fetch_po(plugin), nil)
    http_reply = function() return 1, 404, {}, "Not Found" end
    local _, _, missing_code = MS.fetch_po(plugin)
    eq("fetch_po明确区分404", missing_code, 404)
    local sock = require("socket")
    local saved_util, saved_clock = package.loaded.socketutil, sock.gettime
    local t, reset = 0, 0
    sock.gettime = function() return t end
    package.loaded.socketutil = {
        set_timeout = function(_, block, total) assert(block == 4 and total == 6) end,
        reset_timeout = function() reset = reset + 1 end,
    }
    http_reply = function(req)
        assert(req.sink(string.rep("a", 65536)))
        eq("超出上限的分块中止传输", req.sink("b"), nil)
        return 1, 200
    end
    eq("读取拒绝超大进度文件", MS.fetch_po(plugin), nil)
    eq("写入拒绝超大响应", MS.request(server, "https://dav/x.po", "PUT", "x"), nil)
    http_reply = function(req)
        assert(req.sink(default_po)); t = t + 6
        eq("超时后拒收后续块", req.sink("x"), nil)
        return 1, 200
    end
    eq("超时不能解析部分进度", MS.fetch_po(plugin), nil)
    http_reply = function() t = t + 7; return 1, 404 end
    eq("迟到的404不能触发创建", select(3,MS.fetch_po(plugin)), nil)
    http_reply = function() error("network") end
    eq("网络模块异常时停止", MS.fetch_po(plugin), nil)
    eq("各类失败都重置宿主超时", reset, 5)
    package.loaded.socketutil, sock.gettime = saved_util, saved_clock
    http_reply = saved_reply
end

-- ── 备份 ───────────────────────────────────────────────────────────────────
print("== 覆盖前备份 ==")
do
    local old_lfs=package.loaded["libs/libkoreader-lfs"]
    local count=0
    package.loaded["libs/libkoreader-lfs"]={dir=function()
        local n=0
        return function() n=n+1; if n<=count then return n..".bak" end end,{close=function()end}
    end}
    local tmp = (os.getenv("TEMP") or "/tmp")
    local original_date = os.date
    os.date = function() return "20000101-000000" end
    local path, err = MS.backup_po({ path = tmp }, "book.epub.po", "OLD-LINE\n")
    check("备份成功", path ~= nil, err)
    if path then
        local f = io.open(path, "rb")
        eq("备份内容与云端原值一致", f and f:read("*a"), "OLD-LINE\n")
        if f then f:close() end
        eq("备份文件名带原文件名", path:find("book.epub.po", 1, true) ~= nil, true)
        local second_path = MS.backup_po({ path = tmp }, "book.epub.po", "SECOND-LINE\n")
        check("同秒备份不覆盖已有快照", second_path and second_path ~= path)
        local second = second_path and io.open(second_path, "rb")
        eq("新备份内容独立保留", second and second:read("*a"), "SECOND-LINE\n")
        if second then second:close() end
        local old = io.open(path, "rb")
        eq("旧备份仍是原始内容", old and old:read("*a"), "OLD-LINE\n")
        if old then old:close() end
        os.remove(path)
        if second_path then os.remove(second_path) end
    end
    eq("没有内容时不备份", MS.backup_po({ path = tmp }, "book.epub.po", ""), nil)
    local original_storage = package.loaded["datastorage"]
    package.loaded["datastorage"] = {}
    eq("拿不到设置目录时报错", MS.backup_po({}, "book.epub.po", "X"), nil)
    package.loaded["datastorage"] = original_storage
    eq("备份名拒绝路径穿越", MS.backup_po({}, "../book.po", "X"), nil)
    eq("备份名拒绝反斜杠", MS.backup_po({}, "..\\book.po", "X"), nil)
    eq("备份名拒绝NUL", MS.backup_po({}, "book\0.po", "X"), nil)
    check("新备份位于持久设置目录", path and path:find("/ib-moonsync-settings/inkbridge/moon_backup/", 1, true) ~= nil)
    local util = require("util")
    local original_make = util.makePath
    util.makePath = function() return false, "mkdir denied" end
    local no_dir, dir_err = MS.backup_po({}, "book.po", "old")
    check("持久目录创建失败不写备份", no_dir == nil and dir_err:find("mkdir denied", 1, true))
    util.makePath = original_make

    local FileIO = require("inkbridge_fileio")
    local original_write = FileIO.write
    FileIO.write = function() return false, "disk write failed" end
    local failed_path, failed_err = MS.backup_po({ path = tmp }, "book.epub.po", "OLD-LINE\n")
    eq("备份写入失败不能报告成功", failed_path, nil)
    check("备份写入失败保留原因", type(failed_err) == "string"
        and failed_err:find("disk write failed", 1, true) ~= nil)
    local original_open, writes = io.open, 0
    io.open = function() return nil, "permission denied", 13 end
    FileIO.write = function() writes = writes + 1; return true end
    local unreadable_path, unreadable_err = MS.backup_po({ path = tmp }, "book.epub.po", "OLD-LINE\n")
    eq("已有备份无法检查时拒绝覆盖", unreadable_path, nil)
    eq("已有备份无法检查时不执行写入", writes, 0)
    check("已有备份检查失败保留原因", unreadable_err:find("permission denied", 1, true) ~= nil)
    io.open = original_open
    count=512
    local capped=MS.backup_po({},"book.epub.po","OLD")
    check("备份满后不覆盖也不追加",not capped and writes==0)
    package.loaded["libs/libkoreader-lfs"]=old_lfs
    FileIO.write = original_write
    os.date = original_date
end

-- ── 写入流程:_do_push ──────────────────────────────────────────────────────
print("== 写入流程(备份 → PUT → 回读校验) ==")
do
    local tmp = (os.getenv("TEMP") or "/tmp")
    local new_line = "1234567890123*1146@0#458:93.8%"
    local old_line = "1234567890123*1146@0#458:94%"
    local calls = {}
    local job = { body = new_line, old_body = old_line, filename = "book.epub.po", section = 1146, hash = 458 }
    local plugin = push_plugin(job)
    local original_backup, backup_count = MS.backup_po, 0
    MS.backup_po = function() backup_count = backup_count + 1; return "snapshot.bak" end

    MS.request = function(_, url, method, body, headers)
        calls[#calls + 1] = { url = url, method = method, body = body, headers = headers }
        if method == "PUT" then return 201, "Created", nil, nil end
        if #calls == 1 then return 200, "OK", old_line, nil, { etag = '"v1"' } end
        return 200, "OK", new_line .. "\n", nil, { etag = '"v1"' }
    end

    shown = {}
    MS._do_push(plugin, job)
    eq("先 GET核对、PUT、再GET回读", #calls, 3)
    eq("先读取原值", calls[1].method, "GET")
    eq("第二次是 PUT", calls[2].method, "PUT")
    eq("PUT 的正文就是新行", calls[2].body, new_line)
    eq("PUT 携带 If-Match", calls[2].headers["If-Match"], '"v1"')
    eq("第三次是 GET回读", calls[3].method, "GET")
    check("回读一致时明确报成功",
          shown[#shown] ~= nil and shown[#shown].text:find("一致 ✓", 1, true) ~= nil,
          shown[#shown] and shown[#shown].text)
    check("报出了备份路径",
           shown[#shown] ~= nil and shown[#shown].text:find("备份：", 1, true) ~= nil)
    eq("覆盖前只生成一份备份", backup_count, 1)
    for _, mode in ipairs({ "changed", "no_etag", "weak_etag" }) do
        local writes, backups_before = 0, backup_count
        MS.request = function(_, _, method)
            if method == "PUT" then writes = writes + 1 end
            if mode == "changed" then return 200, "OK", "changed remote" end
            return 200, "OK", old_line, nil, mode == "weak_etag" and { etag = 'W/"v1"' } or nil
        end
        eq("无法安全确认时拒绝覆盖 " .. mode, MS._do_push(plugin, job, { silent = true }), false)
        eq("拒绝覆盖不发送PUT " .. mode, writes, 0)
        eq("拒绝覆盖前不制造备份 " .. mode, backup_count, backups_before)
    end
    local wrong = {}; for k, v in pairs(job) do wrong[k] = v end
    local wrong_calls = 0
    MS.request = function() wrong_calls = wrong_calls + 1 end
    wrong.url = "https://dav/other.epub.po"
    eq("EPUB错误URL拒绝", MS._do_push(plugin, wrong, { silent = true }), false)
    eq("EPUB错URL不发任何请求", wrong_calls, 0)
    wrong.url, wrong.filename = job.url, "other.epub.po"
    eq("EPUB错误文件名拒绝", MS._do_push(plugin, wrong, { silent = true }), false)
    eq("EPUB错文件不发任何请求", wrong_calls, 0)
    for _, rejection in ipairs({ 403, 412, 500 }) do
        MS.request = function(_, _, method)
            if method == "GET" then return 200, "OK", old_line, nil, { etag = '"v1"' } end
            return rejection, "Rejected"
        end
        eq("EPUB条件PUT拒绝不得报成功 " .. rejection, MS._do_push(plugin, job, { silent = true }), false)
    end
    local missing = { body = new_line, filename = "book.epub.po", create_missing = true, section = 1, hash = 2 }
    local missing_plugin = push_plugin(missing)
    local new_calls, backups_before = {}, backup_count
    MS.request = function(_, url, method, body, conditions)
        new_calls[#new_calls + 1] = method
        if #new_calls == 1 then return 404, "Not Found" end
        if method == "PUT" then
            eq("条件创建仅针对尚不存在的目标", conditions["If-None-Match"], "*")
            return 201
        end
        return 200, "OK", new_line
    end
    eq("明确404的EPUB允许条件创建并回读", MS._do_push(missing_plugin, missing, { silent = true }), true)
    eq("条件创建完成GET PUT GET", table.concat(new_calls, ","), "GET,PUT,GET")
    eq("不存在的目标不制造虚假旧备份", backup_count, backups_before)
    local writes = 0
    MS.request = function(_, _, method)
        if method == "PUT" then writes = writes + 1 end
        return 200, "OK", old_line
    end
    eq("原本缺失但现在已存在时停止创建", MS._do_push(missing_plugin, missing, { silent = true }), false)
    eq("目标已存在时不PUT", writes, 0)

    -- 服务器报错:必须说清楚"云端没被改动"
    MS.request = function() return 500, "Internal Server Error" end
    shown = {}
    MS._do_push(plugin, job)
    check("服务器 500 要报失败", shown[#shown] ~= nil
          and shown[#shown].text:find("写入失败", 1, true) ~= nil)
    check("并说明云端未被改动", shown[#shown] ~= nil
          and shown[#shown].text:find("未被改动", 1, true) ~= nil)

    -- 传输层直接失败(返回 nil):也不能崩
    MS.request = function() return nil, nil, nil, "连接超时" end
    shown = {}
    MS._do_push(plugin, job)
    check("传输失败要说清原因", shown[#shown] ~= nil
          and shown[#shown].text:find("连接超时", 1, true) ~= nil)

    job = { body = new_line, old_body = old_line, filename = "book.epub.po", section = 1146, hash = 458 }
    plugin = push_plugin(job)
    local requests = 0
    MS.request = function(_, _, method)
        if method == "PUT" then requests = requests + 1 end
        if method == "PUT" then return 201 end
        return 200, "OK", old_line, nil, { etag = '"v1"' }
    end
    for _, mode in ipairs({ "failure", "exception" }) do
        MS.backup_po = function()
            if mode == "exception" then error("backup failed") end
            return nil, "disk full"
        end
        local ok, brief = MS._do_push(plugin, job, { silent = true })
        eq("EPUB备份失败不报告写入成功 " .. mode, ok, false)
        check("EPUB备份失败保留说明 " .. mode, brief:find("备份失败", 1, true) ~= nil)
    end
    eq("EPUB备份失败或异常均不发PUT", requests, 0)
    MS.backup_po = original_backup

    job.old_body, job.create_missing = nil, true
    for _, mode in ipairs({ "put_exception", "get_exception", "bad_status" }) do
        local calls_for_mode = 0
        MS.request = function(_, url, method, body, headers)
            eq("EPUB只访问当前目标 " .. mode, url, job.url)
            calls_for_mode = calls_for_mode + 1
            if method == "GET" and calls_for_mode == 1 then return 404, "Not Found" end
            if method == "PUT" then
                if mode == "put_exception" then error("request failed") end
                eq("新建带If-None-Match " .. mode, headers["If-None-Match"], "*")
                return 201
            end
            if mode == "get_exception" then error("verify failed") end
            return 500, "Server Error", new_line
        end
        shown = {}
        eq("EPUB请求异常或错误回读不能报告成功 " .. mode, MS._do_push(plugin, job), false)
        if mode == "put_exception" then
            check("EPUB传输异常不谎报云端未改动", shown[#shown].text:find("确认状态", 1, true) ~= nil)
        end
    end
    MS.backup_po = original_backup
    MS.request = REAL_REQUEST
end

-- ── 顺手写回(上传进度时自动执行) ──────────────────────────────────────────
print("== 顺手写回:算得出与算不出 ==")
do
    local tmp = (os.getenv("TEMP") or "/tmp")
    local server = { type = "webdav", address = "https://dav", url = "Books",
                     username = "u", password = "p" }
    -- 假归档的第 1 章:标题「第一章」(3) + 两段(各 5)。
    -- 第二段内偏移 3：紧凑坐标 11，加标题与两段之间的两处分隔得到 15。
    local plugin = {
        path = tmp, server = server,
        ui = { document = {
            file = "fake.epub",
            getXPointer = function() return "/body/DocFragment[1]/body/p[2]/text().3" end,
            getTextFromXPointer = function() return "六七八九十" end,
        } },
    }

    local job, err, kind = MS.build_push_job(plugin)
    check("能算出写入内容", job ~= nil, err)
    if job then
        eq("章节序号(0 基)", job.section, 0)
        eq("章内偏移", job.hash, 15)
        eq("自检标记", job.checked, "已通过")
        -- 11 / 21(全书字数) = 52.38%
        eq("生成的整行", job.body, MS.get_writer_ref(plugin) .. "*0@0#15:52.4%")
        eq("目标 URL", job.url,
           "https://dav/Books/Apps/Books/.Moon+/Cache/fake.epub.po")
        eq("文件名沿用本机书名", job.filename, "fake.epub.po")
    end

    -- 停在标题上(xpointer 没有 p[])属于**正常偶发**,要归到 skip,不能弹错误
    local doc_h = {
        file = "fake.epub",
        getXPointer = function() return "/body/DocFragment[1]/body/h2/text().1" end,
        getTextFromXPointer = function() return "第一章" end,
    }
    local job_h, err_h, kind_h = MS.build_push_job({ path = tmp, server = server,
                                                     ui = { document = doc_h } })
    eq("标题上算不出内容", job_h, nil)
    eq("类别是 skip", kind_h, "skip")
    check("原因说得清", type(err_h) == "string" and err_h:find("段落", 1, true) ~= nil, err_h)

    -- 明确404才可借已学习样本创建；普通读取失败不得创建。
    local saved_fetch = MS.fetch_po
    local heading = { server = server, ui = { document = {
        file = "heading.epub",
        getXPointer = function() return "/body/DocFragment[1]/body/h1/text().0" end,
        getTextFromXPointer = function() return "第四章 湖畔手记" end,
    } } }
    MS.fetch_po = function() return "123*1@0#1:80%" end
    local head = assert(MS.build_push_job(heading))
    eq("已核对章标题可以回写第一个字", head.hash, 0)
    eq("已核对章首方向按零计算", MS.local_position(heading).hash, 0)
    eq("章首回读可还原标题", MS.position_from_po("heading.epub",Moon.parse(head.body)).snippet, "第四章 湖畔手记")
    MS.fetch_po = function() return "123*1@1#1:80%" end
    eq("原记录分块不能猜章首", MS.build_push_job(heading), nil)
    MS.fetch_po = function() error("不应尝试联网") end
    heading.ui.document.getTextFromXPointer = function() return "其他标题" end
    eq("标题不一致不写回", MS.build_push_job(heading), nil)
    for _, h in ipairs({"h1/text().1", "h2/text().0", "h1[2]/text().0", "div/h1/text().0", "img"}) do
        heading.ui.document.getXPointer = function() return "/body/DocFragment[1]/body/" .. h end
        heading.ui.document.getTextFromXPointer = function() return "第四章 湖畔手记" end
        eq("非起点或层级不符跳过：" .. h, MS.build_push_job(heading), nil)
    end
    MS.fetch_po = function() return nil, "HTTP 404", 404 end
    local saved_ref = settings["inkbridge_moon_book_ref"]
    settings["inkbridge_moon_book_ref"] = nil
    local job_e, _, kind_e = MS.build_push_job(plugin)
    eq("没有常量时算不出", job_e, nil)
    eq("类别是 error", kind_e, "error")
    settings["inkbridge_moon_book_ref"] = saved_ref
    local created = MS.build_push_job(plugin)
    check("404且已有样本可准备条件创建", created and created.create_missing == true and not created.old_body)
    for _, failure in ipairs({ "HTTP 503", "timeout", "HTTP 403" }) do
        MS.fetch_po = function() return nil, failure end
        eq("EPUB读取失败不借旧样本创建 " .. failure, MS.build_push_job(plugin), nil)
    end
    MS.fetch_po = function() return "invalid progress" end
    eq("EPUB原记录格式无效不覆盖", MS.build_push_job(plugin), nil)
    MS.fetch_po = saved_fetch
end

print("== 分页模式不翻页立即回传，保持刚跳到的那一行 ==")
do
    local xp = "/body/DocFragment[1]/body/p[2]/text().3"
    local entry = { book_file = "fake.epub", book_id = string.rep("a",32), xpointer = xp }
    local plugin = push_plugin({ filename = "fake.epub.po" })
    local doc = plugin.ui.document
    doc.getXPointer = function() return "/body/DocFragment[1]/body/p[1]/text().0" end
    doc.isXPointerInDocument = function(_, x) return x == xp end
    doc.getTextFromXPointer = function(_, x) return x == xp and "六七八九十" or "一二三四五" end
    plugin.ui.rolling = { getLastProgress = function() return xp end }
    local original, reads = MS.fetch_po, 0
    MS.fetch_po = function() reads = reads + 1; return default_po end
    local job = MS.build_push_job(plugin, entry)
    eq("写回采用逻辑位置而非分页页首", job and job.hash, 15)
    eq("方向提示使用相同的显示坐标", MS.local_position(plugin).hash, 15)
    local pos = MS.position_from_po(doc.file, Moon.parse(job.body))
    eq("显示坐标大于紧凑章长仍可导回", pos and pos.character_offset, 11)
    eq("短段取本段而不跳到后文", pos and pos.snippet, "六七八九十")
    eq("短段内偏移也要保留", pos and pos.anchor_skip, 3)
    eq("越过末端不得跳入下一单元", MS.position_from_po(doc.file,{star=0, hash=17}), nil)
    entry.book_file = "other.epub"
    eq("上传回调切书不读新书进度", MS.build_push_job(plugin,entry), nil)
    entry.book_file, entry.book_id = doc.file, string.rep("b",32)
    eq("同名替换也拒绝", MS.build_push_job(plugin,entry), nil)
    entry.book_id, entry.xpointer = string.rep("a",32), doc:getXPointer()
    eq("上传期间翻页不写另一个位置", MS.build_push_job(plugin,entry), nil)
    plugin.ui.view = { view_mode = "page" }
    doc.getVisiblePageCount = function() return 1 end
    doc.getPageFromXPointer = function() return 4 end
    doc.getCurrentPage = function() return 5 end
    eq("单页模式拒绝其他页的过期逻辑指针", MS.build_push_job(plugin), nil)
    doc.getCurrentPage = function() return 4 end
    doc.getTextFromXPointer = function() return "八九十" end
    eq("不能用局部相同代替整段核对", MS.build_push_job(plugin), nil)
    doc.getTextFromXPointer = function() error("读取失败") end
    eq("段落读取异常不写回", MS.build_push_job(plugin), nil)
    doc.isXPointerInDocument = function() return false end
    eq("逻辑指针失效不退回物理页首", MS.build_push_job(plugin), nil)
    eq("位置不可信不访问云端", reads, 1)
    xp = "/body/DocFragment[1]/body/p[2]/text().0"
    doc.isXPointerInDocument = function(_, x) return x == xp end
    doc.getTextFromXPointer = function() return "六七八九十" end
    local function send(star, at, hash)
        MS.fetch_po = function() return Moon.format("123", star, hash, 38.1, at) end
        return Moon.parse(assert(MS.build_push_job(plugin)).body).hash
    end
    local lp = MS.local_position(plugin)
    eq("第二段段前空隙始于第一段结束处", lp.gap_start, 10)
    eq("段前空行和首字显示同一处正文", MS.describe_direction({section=0,hash=10},lp), "与本机位置相同")
    check("其他分块不能按当前段前空行显示相同", not MS.peek_label({po={star=0,at=1,hash=10}},nil,lp):find("相同",1,true))
    eq("保留段间第一空行", send(0,0,10), 10)
    eq("保留段间第二空行", send(0,0,11), 11)
    eq("上一段末字不能当成空行", send(0,0,9), 12)
    eq("第二段不能复用章首", send(0,0,0), 12)
    eq("不同单元不能复用空行", send(2,0,11), 12)
    eq("不同分块不能复用空行", send(0,1,11), 12)
    xp = "/body/DocFragment[1]/body/p[2]/text().1"
    eq("已进入段内不能继续保留空行", send(0,0,11), 13)
    xp = "/body/DocFragment[1]/body/p[1]/text().0"
    doc.getTextFromXPointer = function() return "一二三四五" end
    eq("短标题章首与首段第一字等价", send(0,0,0), 0)
    eq("保留章首时按源坐标计算比例", Moon.parse(assert(MS.build_push_job(plugin)).body).pct, 0)
    eq("同章首方向提示与写回一致", MS.describe_direction({section=0,hash=0},MS.local_position(plugin)), "与本机位置相同")
    eq("不同单元不能复用章首", send(2,0,0), 5)
    eq("非零分块不复用章首", send(0,1,0), 5)
    eq("标题内部不当成章首", send(0,0,1), 5)
    xp = "/body/DocFragment[1]/body/p[1]/text().1"
    eq("首段已读一个字则更新", send(0,0,0), 6)
    MS.fetch_po = original
end

print("== 顺手写回:开关与静默 ==")
do
    local tmp = (os.getenv("TEMP") or "/tmp")
    local server = { type = "webdav", address = "https://dav", url = "Books" }
    local plugin = {
        path = tmp, server = server,
        ui = { document = {
            file = "fake.epub",
            getXPointer = function() return "/body/DocFragment[1]/body/p[2]/text().3" end,
            getTextFromXPointer = function() return "六七八九十" end,
        } },
    }

    settings["inkbridge_moon_auto_push"] = nil
    eq("默认是开启", MS.auto_enabled(), true)
    MS.set_auto(false)
    eq("可以关掉", MS.auto_enabled(), false)
    eq("关掉后 auto_push 直接返回 nil", MS.auto_push(plugin), nil)
    MS.set_auto(true)

    -- 让 PUT/GET 自洽:GET 回读到的就是刚写下去的那一行
    local last_put
    local saved_fetch = MS.fetch_po
    MS.fetch_po = function() return default_po end
    MS.request = function(_, _, method, body)
        if method == "PUT" then last_put = body; return 201, "Created", nil, nil end
        return 200, "OK", last_put or default_po, nil, { etag = '"v1"' }
    end
    local saved_backup = MS.backup_po
    MS.backup_po = function() return "test-snapshot.bak" end

    shown = {}
    local note = MS.auto_push(plugin)
    check("返回一句话结果", type(note) == "string"
          and note:find("已同步给静读天下", 1, true) ~= nil, note)
    eq("写回提示不把阅读单元当章号", note, "已同步给静读天下（正文约 52.4%）")
    eq("静默模式不额外弹窗(结果由上传提示一起显示)", #shown, 0)
    eq("写下去的确实是刚算出的那一行", last_put, MS.get_writer_ref(plugin) .. "*0@0#15:52.4%")

    -- 静默 ≠ 吞掉失败:失败必须能从返回值里读到
    -- 注意:这里替换的是**导出的模块函数**,用完必须还原 —— 否则后面所有用例
    -- 都会看到这个假的 500,是测试之间的串扰(不是产品行为)。
    MS.request = function() return 500, "err", nil, nil end
    shown = {}
    local job = MS.build_push_job(plugin)
    local ok_silent, brief = MS._do_push(plugin, job, { silent = true })
    eq("静默模式下失败不弹窗", #shown, 0)
    eq("但返回值说失败", ok_silent, false)
    check("并且给出可读原因", type(brief) == "string"
          and brief:find("写入失败", 1, true) ~= nil, brief)
    MS.request = REAL_REQUEST   -- 还原,别把假的 500 留给后面的用例
    MS.fetch_po = saved_fetch
    MS.backup_po = saved_backup

    -- skip 类别自动保持沉默
    local doc_h = {
        file = "fake.epub",
        getXPointer = function() return "/body/DocFragment[1]/body/h2/text().1" end,
    }
    shown = {}
    eq("skip 时返回 nil(连提示都不加)",
       MS.auto_push({ path = tmp, server = server, ui = { document = doc_h } }), nil)
    eq("skip 时确实没弹窗", #shown, 0)
end

-- ── 方向提示(导入确认框里那一句) ─────────────────────────────────────────
print("== 方向提示:远端比本机更早/更晚 ==")
do
    -- 模拟同一阅读单元内，静读天下重新保存后位置提前四字。
    local remote = { section = 167, hash = 1802 }
    local earlier = MS.describe_direction(remote, { section = 167, hash = 1806 })
    check("同章更早:报出差值", type(earlier) == "string"
          and earlier:find("比本机早 4 字", 1, true) ~= nil, earlier)
    check("同章更早:说明会往回退", type(earlier) == "string"
          and earlier:find("会往回退", 1, true) ~= nil, earlier)
    check("提示要短(并进确认框第一行,不换行)", type(earlier) == "string"
          and #earlier < 40 and earlier:find("\n", 1, true) == nil, earlier)

    local later = MS.describe_direction(remote, { section = 167, hash = 1700 })
    check("同章更晚", type(later) == "string"
          and later:find("比本机晚 102 字", 1, true) ~= nil
          and later:find("是前进", 1, true) ~= nil, later)

    local same = MS.describe_direction(remote, { section = 167, hash = 1802 })
    check("完全相同要明说", type(same) == "string"
          and same:find("与本机位置相同", 1, true) ~= nil, same)

    local ch_early = MS.describe_direction({ section = 100, hash = 5 },
                                           { section = 167, hash = 1806 })
    eq("跨单元只报方向，不猜章节", ch_early, "比本机更早")

    local ch_late = MS.describe_direction({ section = 200, hash = 5 },
                                          { section = 167, hash = 1806 })
    eq("跨单元更晚", ch_late, "比本机更晚")

    eq("缺远端返回 nil", MS.describe_direction(nil, { section = 1, hash = 1 }), nil)
    eq("缺字段返回 nil", MS.describe_direction({}, { section = 1, hash = 1 }), nil)
    eq("缺本机返回 nil", MS.describe_direction(remote, nil), nil)
end

print("== 本机位置(方向提示的输入) ==")
do
    -- 假归档第 1 章:标题「第一章」(3 字) + 两段(各 5 字);
    -- 第 2 个 <p> 段内第 3 字 → 3 + 5 + 3 = 11
    local plugin = {
        ui = { document = {
            file = "fake.epub",
            getXPointer = function() return "/body/DocFragment[1]/body/p[2]/text().3" end,
        } },
    }
    local pos = MS.local_position(plugin)
    check("能算出本机位置", pos ~= nil)
    if pos then
        eq("  章节序号", pos.section, 0)
        eq("  章内偏移", pos.hash, 15)
    end
    eq("没开书时返回 nil", MS.local_position({ ui = {} }), nil)
    eq("取不到 xpointer 时返回 nil",
       MS.local_position({ ui = { document = { file = "fake.epub" } } }), nil)
    eq("xpointer 解析不出时返回 nil",
       MS.local_position({ ui = { document = { file = "fake.epub",
           getXPointer = function() return "没有 DocFragment" end } } }), nil)
end

print("== 下载列表里的静读天下一行 ==")
do
    eq("取不到数据时的文案", MS.peek_label(nil, 1000), "静读天下：无数据")
    eq("缺字段也当无数据", MS.peek_label({}, 1000), "静读天下：无数据")

    local t = MS.format_time(1000)
    check("format_time 是「月-日 时:分」",
          type(t) == "string" and t:match("^%d%d%-%d%d %d%d:%d%d$") ~= nil, t)
    eq("format_time(nil) 返回 nil", MS.format_time(nil), nil)

    local peek = { po = { star = 167, hash = 200, pct = 62.0 }, modified = 1000 }
    eq("绝对时间（相对时间）+ 百分比",
       MS.peek_label(peek, 1000 + 180),
       string.format("静读天下 · %s（3 分钟前） · 62.0%%", t))
    eq("有本机位置时再给方向",
       MS.peek_label(peek, nil, { section = 167, hash = 100 }),
       string.format("静读天下 · %s · 62.0%% · 比本机晚 100 字，是前进", t))
    eq("没有服务器时间就省掉那一段",
       MS.peek_label({ po = { star = 0, hash = 0, pct = 12.8 } }, 1000), "静读天下 · 12.8%")
end

-- ── 下载列表要的那"一眼":取 .po + 服务器时间 ──────────────────────────────
-- 这是**打开书时自动核对**和**下载列表**共用的取数口。它的失败全部要落到 nil,
-- 由调用方决定怎么显示;唯一不能做的是"拿半截数据去跳转"或"因为拿不到时间就
-- 把已经拿到的进度丢掉"。
print("== peek_po（取 .po 与它的服务器时间）==")
do
    MS.request = REAL_REQUEST   -- 兜底:前面的桩不许泄漏进来
    local SERVER = {
        type = "webdav", address = "https://dav.jianguoyun.com/dav",
        url = "/books", username = "u", password = "p",
    }
    -- 进度格式示例：写入端标识*阅读单元@0#章内偏移:百分比%
    local PO_BODY = "1234567890123*167@0#200:62%"
    local BOOK_NAME = "示例书.epub.po"

    local called, got
    local function peek(plugin)
        called, got, last_request = false, nil, nil
        MS.peek_po(plugin, function(r) called, got = true, r end)
        return called, got
    end
    local function book_plugin()
        return { server = SERVER,
                 ui = { document = { file = "/mnt/onboard/书库/示例书.epub" } } }
    end
    local function reply(code, body)
        return function(req)
            if req.sink and body then req.sink(body) end
            return 1, code, {}, "HTTP/1.1 " .. tostring(code)
        end
    end

    list_folder_reply = { ok = true, items = {} }
    http_reply = reply(200, PO_BODY)

    -- ① 没开书 / 没配服务器 / 推不出书名:静默回调 nil,而且**一个请求都不发**
    local c, g = peek({ server = SERVER, ui = {} })
    eq("没开书也要回调(不能吊死调用方)", c, true)
    eq("  结果是 nil", g, nil)
    eq("  不发任何请求", last_request, nil)

    c, g = peek({ ui = { document = { file = "/x.epub" } } })
    eq("没配服务器:回调 nil", c, true)
    eq("  结果 nil", g, nil)
    eq("  也不发请求", last_request, nil)

    c, g = peek({ server = SERVER, ui = { document = { file = "/mnt/onboard/" } } })
    eq("书名推不出来:回调 nil", c, true)
    eq("  结果 nil", g, nil)
    eq("  仍然不发请求", last_request, nil)

    -- ② 请求没拿到正常正文:一律当"没数据"
    http_reply = reply(404, "not found")
    c, g = peek(book_plugin())
    eq("404 → 回调 nil", c, true)
    eq("  结果 nil", g, nil)

    http_reply = function(req) if req.sink then req.sink("") end return 1, 200, {}, "HTTP/1.1 200 OK" end
    c, g = peek(book_plugin())
    eq("200 但正文为空 → 回调 nil", c, true)
    eq("  结果 nil", g, nil)

    http_reply = reply(200, "<html>不是 .po</html>")
    c, g = peek(book_plugin())
    eq("正文不是 .po → 回调 nil", c, true)
    eq("  结果 nil", g, nil)

    http_reply = function() return false, "timeout" end
    c, g = peek(book_plugin())
    eq("网络断了 → 回调 nil", c, true)
    eq("  结果 nil", g, nil)

    -- ③ 成功路径:解析 + 文件名 + URL + 服务器时间
    http_reply = reply(200, PO_BODY)
    list_folder_calls = {}
    list_folder_reply = { ok = true, items = {
        { is_file = true, text = "别本.epub.po",   modification = 111 },
        { is_file = true, text = BOOK_NAME,        modification = 1700000000 },
    } }
    c, g = peek(book_plugin())
    eq("成功:回调有数据", c, true)
    check("  po 已解析", type(g) == "table" and type(g.po) == "table")
    eq("  spine 序号", g and g.po and g.po.star, 167)
    eq("  章内偏移", g and g.po and g.po.hash, 200)
    eq("  百分比", g and g.po and g.po.pct, 62)
    eq("  文件名是「书名.epub.po」", g and g.filename, BOOK_NAME)

    local esc = Moon.uri_escape(BOOK_NAME)
    check("  URL 指向同步目录里的这个文件",
          type(g) == "table" and type(g.url) == "string"
          and g.url:sub(-#esc) == esc, g and g.url)
    check("  URL 用的是配置里的静读天下目录",
          type(g) == "table" and type(g.url) == "string"
          and g.url:find("/books/Apps/Books/.Moon+/Cache/", 1, true) ~= nil, g and g.url)
    eq("  取时间只列了一次目录", #list_folder_calls, 1)
    eq("  列的就是那个目录", list_folder_calls[1], "/books/Apps/Books/.Moon+/Cache")

    local off = os.difftime(os.time(), os.time(os.date("!*t")))
    eq("  时间取服务器给的那个(补回本地时区偏移)",
       g and g.modified, 1700000000 + off)

    -- ④ 目录里没有这本书:拿不到时间,但**不能因此把进度丢掉**
    list_folder_reply = { ok = true, items = {
        { is_file = true, text = "别本.epub.po", modification = 111 },
    } }
    c, g = peek(book_plugin())
    eq("列表里没这本书:仍然回调", c, true)
    eq("  只是没有时间", g and g.modified, nil)
    check("  进度照样带出来", g and g.po and g.po.pct == 62)

    -- ⑤ 列目录整个失败(没网 / 权限):同上,只少一个时间
    list_folder_reply = { ok = false, items = nil, err = "boom" }
    c, g = peek(book_plugin())
    eq("列目录失败:仍然回调", c, true)
    eq("  时间也是 nil", g and g.modified, nil)
    check("  进度依旧在", g and g.po and g.po.star == 167)

    -- ⑥ 时间戳坏掉(字符串):不能算成数字,只能当没有
    list_folder_reply = { ok = true, items = {
        { is_file = true, text = BOOK_NAME, modification = "不是数字" },
    } }
    c, g = peek(book_plugin())
    eq("坏时间当没有", g and g.modified, nil)

    -- ⑦ GET 用的是 GET,而且带着账号(WebDAV 基本认证)
    http_reply = reply(200, PO_BODY)
    list_folder_reply = { ok = true, items = {} }
    peek(book_plugin())
    eq("  用 GET 取 .po", last_request and last_request.method, "GET")
    eq("  带上用户名", last_request and last_request.user, "u")
    eq("  GET 必须给 sink(否则正文收不到)",
       type(last_request and last_request.sink), "function")
end

-- ── 导入交给跳转流程的那份记录 ─────────────────────────────────────────────
-- 静读天下先换算整书 Unicode 字符坐标，再以唯一正文命中确认跳转；不映射 DocFragment。
-- 这里把 import_from_moon 交给 confirm_jump 的记录原样截下来检查。
print("== import_from_moon 交给 confirm_jump 的记录 ==")
do
    MS.request = REAL_REQUEST
    local WebDAV = require("inkbridge_webdav")
    local REAL_CONFIRM = WebDAV.confirm_jump
    local got_remote, got_opts
    WebDAV.confirm_jump = function(_, remote, opts)
        got_remote, got_opts = remote, opts
    end
    local function fake_http(code, body)
        return function(req)
            if req.sink and body then req.sink(body) end
            return 1, code, {}, "HTTP/1.1 " .. tostring(code)
        end
    end

    http_reply = fake_http(200, "1234567890123*2@0#2:71.4%")
    list_folder_reply = { ok = true, items = {} }
    local plugin = {
        server = { type = "webdav", address = "https://dav.jianguoyun.com/dav",
                   url = "/books", username = "u", password = "p" },
        ui = { document = { file = "fake.epub",
                            getXPointer = function() return nil end } },
    }
    -- 检查统一坐标换算后的跳转参数；正文锚点提取由上方假归档用例覆盖。
    local REAL_SNIPPET = Moon.snippet_in_blocks
    Moon.snippet_in_blocks = function() return "顾慎为很清楚这些刀客的热情能持续多久" end

    local ok, err = pcall(MS.import_from_moon, plugin, {})
    WebDAV.confirm_jump = REAL_CONFIRM
    Moon.snippet_in_blocks = REAL_SNIPPET

    check("导入流程不炸", ok, err)
    check("走到了跳转一步", got_remote ~= nil)
    eq("跳转记录携带完整书籍身份", got_remote and got_remote.book_id, string.rep("a", 32))
    eq("带首行文字锚点", type(got_remote and got_remote.text_anchor), "string")
    eq("不把 Moon+ 章节映射成 KOReader fragment", got_remote and got_remote.fragment, nil)
    eq("启用全书唯一命中校验", got_remote and got_remote.require_unique_text, true)
    check("只附整书字符比例供展示", got_remote
        and math.abs(got_remote.character_percent - 15 / 21) < 0.000001)
    check("不传章节/页数比例参与消歧或兜底", got_remote
        and got_remote.pos_percent == nil and got_remote.percent == nil)
    check("没被自动确认(菜单路径要弹确认框)",
        not (got_opts and got_opts.already_confirmed))

    last_request = nil
    MS.import_from_moon(plugin, { expected_book_id = string.rep("b", 32) })
    eq("自动核对对话框属于旧书时不再请求或跳转", last_request, nil)
end

print("== EPUB 分批统计、低内存与过期回调 ==")
do
    local UI, sock = require("ui/uimanager"), require("socket")
    local reader = require("ffi/archiver").Reader
    local schedule, unschedule, clock, open, new = UI.scheduleIn, UI.unschedule, sock.gettime, io.open, reader.new
    local lfs_key = "libs/libkoreader-lfs"
    local old_lfs, stamp = package.loaded[lfs_key], 10
    package.loaded[lfs_key] = { attributes = function() return { size = 10, modification = stamp } end }
    local pending, t, closes, low, broken = nil, 0, 0, false, false
    sock.gettime = function() t = t + 0.04; return t end
    UI.scheduleIn = function(_, delay, fn) assert(not pending and delay > 0); pending = fn end
    UI.unschedule = function(_, fn) assert(fn == pending); pending = nil end
    io.open = function(path, ...)
        if path ~= "/proc/meminfo" then return open(path, ...) end
        return { close = function() end, read = function()
            return low and "MemFree: 10000 kB\nBuffers: 20000 kB\nCached: 26000 kB\nShmem: 40000 kB"
                or "MemAvailable: 82000 kB\nMemFree: 1024 kB"
        end }
    end
    reader.new = function(...)
        local arc = new(...)
        arc.close = function() closes = closes + 1 end
        if broken then
            local extract = arc.extractToMemory
            arc.extractToMemory = function(self, key)
                if key:find("c2.xhtml",1,true) then return nil end
                return extract(self, key)
            end
        end
        return arc
    end
    local function drain()
        for i = 1, 12 do
            if not pending then return end
            local step = pending; pending = nil; step()
        end
        error("统计回调没有结束")
    end
    local file = "async.epub"
    local function key() return "inkbridge_moon_coordinate_metrics:" .. file .. "|10|" .. stamp end
    local active, calls, reason = true, 0, nil
    local function alive() return active end
    local function done(err) calls = calls + 1; reason = err end
    MS.prepare_metrics(file, alive, done)
    check("冷统计交还 UI 且不缓存半本", pending and calls == 0 and not settings[key()])
    local busy
    MS.prepare_metrics(file, alive, function(err) busy = err end)
    check("重复点击不会开第二份扫描", busy and calls == 0)
    local late = pending
    active = false; drain(); late()
    check("切书取消只回调一次并释放归档", reason and calls == 1 and closes == 1 and not settings[key()])
    active = true; MS.prepare_metrics(file, alive, done); t = t + 91; drain()
    check("超时后无半成品和残留任务", reason:find("超时",1,true) and closes == 2 and not settings[key()])
    low = true; MS.prepare_metrics(file, alive, done)
    check("低内存扣除共享缓存后不打开书", reason:find("内存",1,true) and closes == 2 and not pending)
    low = false; MS.prepare_metrics(file, alive, done); stamp = 11; drain()
    check("统计期间修改原书不写缓存", reason and closes == 3 and not settings[key()])
    broken = true; MS.prepare_metrics(file, alive, done); drain()
    check("后半本无法读取时拒绝残缺映射", reason and closes == 4 and not settings[key()])
    broken = false; MS.prepare_metrics(file, alive, done); active = false
    MS.prepare_metrics(file, function() return true end, done); drain()
    check("关闭预览后导入可立即接手", not reason and closes == 6 and calls == 7 and settings[key()].total == 21)
    MS.prepare_metrics(file, alive, done)
    check("已缓存无需重新打开或调度", calls == 8 and closes == 6 and not pending)
    stamp = 12; UI.scheduleIn = function() error("调度失败") end
    MS.prepare_metrics(file, function() return true end, done)
    check("调度异常释放归档与锁", reason and closes == 7 and not pending)
    UI.scheduleIn = function(_, _, fn) pending = fn end
    local previous_calls = calls
    MS.prepare_metrics(file, function() return true end, done)
    local stale = assert(pending)
    require("inkbridge_lifecycle").invalidate(); stale()
    check("失效时撤销正文统计并释放归档，迟到回调不更新界面", not pending and calls == previous_calls and closes == 8 and not settings[key()])
    local xp = "/body/DocFragment[1]/body/p[1]/text().0"
    local doc = { file = file, getXPointer = function() return xp end }
    local p = { ui = { document = doc }, server = { type = "webdav", address = "https://dav", url = "Books" } }
    local jump, fetch, jumps = MS._jump_from_po, MS.fetch_po, 0
    MS._jump_from_po = function() jumps = jumps + 1 end
    MS.fetch_po = function() return default_po end
    MS.import_from_moon(p); p.server.url = "other"; drain()
    check("统计中原地改变目标取消导入", not settings[key()] and jumps == 0)
    MS.import_from_moon(p); p._close_upload_started = true; drain(); p._close_upload_started = nil
    check("关书后不访问旧文档", not settings[key()] and jumps == 0)
    MS.import_from_moon(p); p.ui.document = { file = file }; drain(); p.ui.document = doc
    check("同路径换文档也取消", not settings[key()] and jumps == 0)
    MS.import_from_moon(p); xp = xp .. "1"; drain()
    check("正文统计期间翻页不跳转", settings[key()] and jumps == 0)
    stamp = 13; MS.import_from_moon(p); drain()
    check("位置未变且核对完成才继续跳转", jumps == 1 and not pending)
    MS._jump_from_po, MS.fetch_po = jump, fetch
    UI.scheduleIn, UI.unschedule, sock.gettime, io.open, reader.new = schedule, unschedule, clock, open, new
    package.loaded[lfs_key] = old_lfs
end

-- ── 兼容平台 + 手动选进度文件 ─────────────────────────────────────────────
print("== 兼容平台(只有静读天下真能用) ==")
do
    settings["inkbridge_platform"] = nil
    eq("没设置过时用默认平台", MS.get_platform().id, "moon")
    eq("认不出的 id 也回落到默认", MS.platform("不存在的东西").id, "moon")
    eq("按 id 取得到", MS.platform("legado").name, "开源阅读（Legado）")

    eq("默认目录来自当前平台", MS.default_dir(), "Apps/Books/.Moon+/Cache")

    -- 待破译的平台:**只能识别空集**,绝不能退化成"全部认下"
    local legado = MS.platform("legado")
    eq("没破译的扩展名:不认 .po", MS.is_progress_file("x.epub.po", legado), false)
    eq("没破译的扩展名:也不认别的", MS.is_progress_file("随便什么", legado), false)

    -- 静读天下认 .po,大小写不敏感;其余一律不认
    local moon = MS.platform("moon")
    eq("认 .po", MS.is_progress_file("示例书.epub.po", moon), true)
    eq("认大写 .PO", MS.is_progress_file("BOOK.EPUB.PO", moon), true)
    eq("不认 .txt(那是墨桥自己的记录)", MS.is_progress_file("x.InkBridge.txt", moon), false)
    eq("不认书名里带 po 三字母的", MS.is_progress_file("po.epub", moon), false)
    eq("不认 epub 本体", MS.is_progress_file("示例书.epub", moon), false)
    eq("空名字不认", MS.is_progress_file("", moon), false)
    eq("nil 不认", MS.is_progress_file(nil, moon), false)
    eq("没有扩展名的空串不认", MS.is_progress_file("abc", { ext = "" }), false)

    -- 第三种状态:格式**已经破译完了**,是那边的通道读不懂 KOReader 的位置。
    -- 文案必须与"还没破译"区分开 —— 否则用户会以为再给一份样本就能用,
    -- 该通道无法识别 KOReader 的位置。
    local readest = MS.platform("readest")
    eq("Readest 标为不建议接", readest.status, "unsupported")
    eq("它同样一个文件都不认", MS.is_progress_file("config.json", readest), false)
    check("菜单标签写明不建议接",
          MS.platform_label(readest):find("不建议接", 1, true) ~= nil,
          MS.platform_label(readest))
    eq("能用的平台标签不加后缀", MS.platform_label(moon), moon.name)
    eq("还没破译的标签写待破译",
       MS.platform_label(legado), legado.name .. "（格式待破译）")
    check("说明里点出真原因(CFI/xpointer)",
          MS.platform_reason(readest, false):find("xpointer", 1, true) ~= nil,
          MS.platform_reason(readest, false))
    check("真原因里不该再提「破译」——它早就破了",
          MS.platform_reason(readest, false):find("破译", 1, true) == nil,
          MS.platform_reason(readest, false))
    check("点它的弹窗要给出该走哪条路",
          MS.platform_reason(readest, true):find("阅读同步", 1, true) ~= nil,
          MS.platform_reason(readest, true))
    check("还能救的那家仍然只说破译",
          MS.platform_reason(legado, false):find("破译", 1, true) ~= nil,
          MS.platform_reason(legado, false))

    -- 切平台必须连带换目录:留着上一家的目录会让新平台去读旧平台的文件夹
    MS.set_dir("我自己改过的目录")
    eq("先确认目录确实被改过", MS.get_dir(), "我自己改过的目录")
    MS.set_platform("moon")
    eq("切到静读天下:目录回到它自己的默认值", MS.get_dir(), "Apps/Books/.Moon+/Cache")
    eq("平台设置已保存", settings["inkbridge_platform"], "moon")
    settings["inkbridge_platform"] = nil
end

print("== 手动选进度文件(自己列目录,不用 KOReader 的文件选择器) ==")
do
    local SERVER2 = { type = "webdav", address = "https://dav.example.com/dav",
                      url = "/books", username = "u", password = "p" }
    settings["inkbridge_platform"] = nil

    -- ① 没配服务器 / 格式没破译:明确说原因,不是默默给个空列表
    local got_files, got_err
    MS.list_progress_files({ server = { type = "dropbox" }, ui = {} },
                           function(f, e) got_files, got_err = f, e end)
    eq("没配 WebDAV:拿不到列表", got_files, nil)
    check("并说明原因", type(got_err) == "string" and got_err:find("WebDAV", 1, true) ~= nil, got_err)

    settings["inkbridge_platform"] = "legado"
    MS.list_progress_files({ server = SERVER2, ui = {} },
                           function(f, e) got_files, got_err = f, e end)
    eq("格式没破译:拿不到列表", got_files, nil)
    check("并说明是没破译",
          type(got_err) == "string" and got_err:find("破译", 1, true) ~= nil, got_err)

    -- 已经破译但通道不兼容的那家:同样列不出东西,但**原因必须不一样** ——
    -- 用户看完得知道"别再找样本了,换条路"。
    settings["inkbridge_platform"] = "readest"
    got_files, got_err = nil, nil
    MS.list_progress_files({ server = SERVER2, ui = {} },
                           function(f, e) got_files, got_err = f, e end)
    eq("通道不兼容:也拿不到列表", got_files, nil)
    check("原因是通道而不是缺样本",
          type(got_err) == "string" and got_err:find("xpointer", 1, true) ~= nil, got_err)
    check("并且不再说「破译」",
          type(got_err) == "string" and got_err:find("破译", 1, true) == nil, got_err)
    settings["inkbridge_platform"] = nil
    MS.set_platform("moon")

    -- ② 只挑出 .po,别的文件一律不算(目录里很可能还躺着墨桥自己的记录)
    list_folder_calls = {}
    list_folder_reply = { ok = true, items = {
        { is_file = true, text = "示例书.epub.po",       modification = 100 },
        { is_file = true, text = "墨桥记录.InkBridge.txt", modification = 900 },
        { is_file = true, text = "别的书.epub.po",        modification = 300 },
        { is_file = true, text = "封面.jpg",              modification = 500 },
        { is_file = false, text = "子目录" },
    } }
    got_files, got_err = nil, nil
    MS.list_progress_files({ server = SERVER2, ui = {} },
                           function(f, e) got_files, got_err = f, e end)
    check("拿到了列表", type(got_files) == "table")
    eq("只留两个 .po", type(got_files) == "table" and #got_files or -1, 2)
    eq("按时间从新到旧排", got_files and got_files[1] and got_files[1].name, "别的书.epub.po")
    eq("  次新的排第二", got_files and got_files[2] and got_files[2].name, "示例书.epub.po")
    eq("列的是配置里的目录", list_folder_calls[1], "/books/Apps/Books/.Moon+/Cache")
    eq("没有错误", got_err, nil)

    -- 时间坏掉时:不炸,只当没有时间(排序退化成按名字)
    list_folder_reply = { ok = true, items = {
        { is_file = true, text = "b.epub.po", modification = "坏" },
        { is_file = true, text = "a.epub.po", modification = nil },
    } }
    MS.list_progress_files({ server = SERVER2, ui = {} },
                           function(f) got_files = f end)
    eq("坏时间的排在后面也要有名字可比", got_files and got_files[1] and got_files[1].name, "a.epub.po")

    -- ③ 列目录失败:如实报错,不能变成"这个目录是空的"
    list_folder_reply = { ok = false, items = nil, err = "boom" }
    MS.list_progress_files({ server = SERVER2, ui = {} },
                           function(f, e) got_files, got_err = f, e end)
    eq("列目录失败:拿不到列表", got_files, nil)
    check("带上原始原因", type(got_err) == "string" and got_err:find("boom", 1, true) ~= nil, got_err)

    -- ④ 弹出来的列表必须:每份 .po 一个按钮 + **永远**留一条手动输入 + 取消
    list_folder_reply = { ok = true, items = {
        { is_file = true, text = "示例书.epub.po", modification = 1700000000 },
        { is_file = true, text = "别本.epub.po",   modification = 100 },
    } }
    last_buttondialog = nil
    local picked
    MS.pick_po({ server = SERVER2, ui = {} }, function(n) picked = n end)
    check("弹出了选择框", last_buttondialog ~= nil)
    local labels = {}
    for _, row in ipairs(last_buttondialog and last_buttondialog.buttons or {}) do
        labels[#labels + 1] = row[1] and row[1].text
    end
    eq("按钮数 = 两个文件 + 手动输入 + 取消", #labels, 4)
    check("第一项是那份 .po(带时间)",
          type(labels[1]) == "string" and labels[1]:find("示例书.epub.po", 1, true) ~= nil
          and labels[1]:find(MS.format_time(1700000000), 1, true) ~= nil, labels[1])
    eq("倒数第二项是手动输入", labels[3], "手动输入文件名…")
    eq("最后一项是取消", labels[4], "取消")

    -- 点第一项 → 回调文件名(不是内容、不是 URL)
    last_buttondialog.buttons[1][1].callback()
    eq("选中的文件名回调出来", picked, "示例书.epub.po")

    -- ⑤ 目录里一个 .po 都没有:仍然要弹出(否则手动输入这条路就没了),
    --    并且要把"为什么是空的"说清楚
    list_folder_reply = { ok = true, items = {} }
    last_buttondialog, shown = nil, {}
    MS.pick_po({ server = SERVER2, ui = {} }, function() end)
    check("空目录也弹出选择框", last_buttondialog ~= nil)
    eq("只剩两条出路", #(last_buttondialog and last_buttondialog.buttons or {}), 2)
    eq("一条是手动输入", last_buttondialog.buttons[1][1].text, "手动输入文件名…")
    check("并且解释了目录为什么是空的",
          #shown > 0 and type(shown[#shown].text) == "string"
          and shown[#shown].text:find("没有 .po 文件", 1, true) ~= nil,
          #shown > 0 and shown[#shown].text or "没有弹任何东西")

    -- ⑥ 手动输入:默认值给自动推出来的那个名字(用户多半只需改几个字)
    local plugin_v = { server = SERVER2,
                       ui = { document = { file = "/mnt/onboard/书库/示例书.epub" } } }
    last_inputdialog = nil
    MS._ask_po_name(plugin_v, function() end)
    check("弹出了输入框", last_inputdialog ~= nil)
    eq("默认值 = 本机文件名 + .po", last_inputdialog and last_inputdialog.input, "示例书.epub.po")

    -- ⑦ import_named 必须把文件名一路传到请求上(否则"手动选"等于没选)
    http_reply = function(req)
        if req.sink then req.sink("1234567890123*167@0#200:62%") end
        return 1, 200, {}, "HTTP/1.1 200 OK"
    end
    list_folder_reply = { ok = true, items = {} }
    last_request = nil
    local want_name = "云端那份不一样的名字.epub.po"
    local want_esc  = Moon.uri_escape(want_name)
    MS.import_named(plugin_v, want_name)
    check("请求发的是手动选中的那个名字(按 URL 规则转义)",
          last_request ~= nil and type(last_request.url) == "string"
          and last_request.url:sub(-#want_esc) == want_esc,
          last_request and last_request.url)
    last_request = nil
    MS.import_named(plugin_v, "")
    eq("空名字不发请求", last_request, nil)

    -- ⑧ 只读元数据:整个流程里一次 PUT/DELETE 都不能有
    --    (列目录是 PROPFIND,由 provider 统一发;这里能验的是"没有写动作")
    last_request = nil
    MS.import_named(plugin_v, "x.epub.po")
    eq("取进度文件只用 GET", last_request and last_request.method, "GET")
end

print("== 目录换算（云浏览器选中的那一层 → 设置值）==")
do
    local TARGET = "我的同步/墨桥"

    -- 在目标之内 → 存**相对路径**(与默认值同一种形态,以后改目标会跟着走)
    eq("目标内一层", MS.dir_from_chosen(TARGET, TARGET .. "/Apps"), "Apps")
    eq("目标内多层", MS.dir_from_chosen(TARGET, TARGET .. "/Apps/Books/.Moon+/Cache"),
       "Apps/Books/.Moon+/Cache")
    -- 在目标之外 → 存**绝对路径**(从服务器根算起)
    eq("目标之外", MS.dir_from_chosen(TARGET, "别的目录/xx"), "/别的目录/xx")
    eq("不是目标的同级前缀（墨桥2 ≠ 墨桥）",
       MS.dir_from_chosen(TARGET, "我的同步/墨桥2"), "/我的同步/墨桥2")
    -- 两边都给足斜杠:比较前要归一,否则"看起来在同一层"其实拼不上
    eq("两端斜杠归一",
       MS.dir_from_chosen("/" .. TARGET .. "/", "/" .. TARGET .. "/Apps/"), "Apps")
    -- 没有目标可比:只能按绝对路径记,这是唯一无歧义的表示
    eq("没有目标时按绝对路径记", MS.dir_from_chosen("", "Apps/Books"), "/Apps/Books")
    eq("没有目标、带斜杠", MS.dir_from_chosen(nil, "/Apps/"), "/Apps")

    -- 选中"就是目标本身"必须**拒绝**:空路径会被 normalize_dir 换成默认目录,
    -- 存下去等于把用户刚选的目录悄悄改掉。
    local d, err = MS.dir_from_chosen(TARGET, TARGET)
    eq("选中的是目标本身 → 不返回目录", d, nil)
    check("  并说明为什么（空目录没法表示）",
          type(err) == "string" and err:find("本身", 1, true) ~= nil, err)
    d, err = MS.dir_from_chosen(TARGET, TARGET .. "/")
    eq("  尾斜杠也算同一个目录", d, nil)
    d, err = MS.dir_from_chosen(TARGET, "")
    eq("没选中任何目录 → 不返回目录", d, nil)
    check("  并说明原因", type(err) == "string" and err:find("没有选中", 1, true) ~= nil, err)
    d, err = MS.dir_from_chosen(TARGET, nil)
    eq("nil 同样拒绝", d, nil)

    -- apply_dir_choice:校验服务器 → 换算 → 保存;每条失败路径都必须**不改设置**
    MS.set_platform("moon")
    local P = { server = { type = "webdav", address = "https://dav.example.com/dav",
                           username = "u", password = "p", url = TARGET }, ui = {} }
    settings["inkbridge_moon_dir"] = nil

    local ok, msg = MS.apply_dir_choice(P, { address = "https://dav.example.com/dav",
                                             url = TARGET .. "/Apps/Books/.Moon+/Cache" })
    eq("同服务器 + 目标内 → 成功", ok, true)
    eq("  存的是相对路径", settings["inkbridge_moon_dir"], "Apps/Books/.Moon+/Cache")
    check("  提示里给出最终值",
          type(msg) == "string" and msg:find("Apps/Books/.Moon+/Cache", 1, true) ~= nil, msg)

    -- 换了服务器 = 换了命名空间:选中的路径是相对**那台**的,而墨桥取文件永远
    -- 拼在已保存的那台上 —— 放进去的表现是"能取到路径但读不到文件"。
    local before = settings["inkbridge_moon_dir"]
    ok, msg = MS.apply_dir_choice(P, { address = "https://另一台.example.com/dav", url = "x/y" })
    eq("另一台服务器 → 拒绝", ok, false)
    eq("  设置一点没动", settings["inkbridge_moon_dir"], before)
    check("  提示里点名那台服务器",
          type(msg) == "string" and msg:find("另一台.example.com", 1, true) ~= nil, msg)

    ok, msg = MS.apply_dir_choice(P, { address = "https://dav.example.com/dav", url = TARGET })
    eq("选中目标本身 → 拒绝", ok, false)
    eq("  设置一点没动", settings["inkbridge_moon_dir"], before)
    check("  并且说明该怎么办",
          type(msg) == "string" and msg:find("本身", 1, true) ~= nil, msg)

    ok, msg = MS.apply_dir_choice(P, nil)
    eq("什么都没选中 → 拒绝", ok, false)
    check("  也有话说", type(msg) == "string" and #msg > 0, msg)

    -- 目标之外:按绝对路径存,而且要真的能用来取文件
    ok = MS.apply_dir_choice(P, { address = "https://dav.example.com/dav",
                                  url = "别处/静读天下" })
    eq("目标之外 → 成功", ok, true)
    eq("  存成绝对路径", settings["inkbridge_moon_dir"], "/别处/静读天下")
    eq("  取文件时从服务器根算起（忽略目标）",
       Moon.build_url("https://dav.example.com/dav", TARGET,
                      settings["inkbridge_moon_dir"], "x.po"),
       "https://dav.example.com/dav/别处/静读天下/x.po")
    eq("  目标内相对路径仍然走目标",
       Moon.build_url("https://dav.example.com/dav", TARGET, "Apps/Books", "x.po"),
       "https://dav.example.com/dav/我的同步/墨桥/Apps/Books/x.po")

    settings["inkbridge_moon_dir"] = nil
end

print("== 手动输入目录（云浏览器不可用时的兜底）==")
do
    MS.set_platform("moon")
    settings["inkbridge_moon_dir"] = nil
    last_inputdialog = nil
    MS.ask_dir()
    check("弹出了输入框", last_inputdialog ~= nil)
    eq("预填当前值", last_inputdialog and last_inputdialog.input,
       "Apps/Books/.Moon+/Cache")

    last_inputdialog._typing = "  别的/目录/  "
    last_inputdialog.buttons[1][2].callback()
    eq("保存时去掉首尾空白", settings["inkbridge_moon_dir"], "别的/目录")

    -- 空输入不许写:空会被 normalize_dir 换成默认目录,等于用户什么都没干却改了设置
    last_inputdialog._typing = "   "
    shown = {}
    last_inputdialog.buttons[1][2].callback()
    eq("空输入不写设置", settings["inkbridge_moon_dir"], "别的/目录")
    check("并说明原因",
          #shown > 0 and type(shown[#shown].text) == "string"
          and shown[#shown].text:find("不能为空", 1, true) ~= nil,
          #shown > 0 and shown[#shown].text or "没有弹任何东西")

    settings["inkbridge_moon_dir"] = nil
    MS.set_platform("moon")
end

print("== TXT 导入、方向、写回与覆盖保护 ==")
do
    local old_profile = G_reader_settings:readSetting(MS.TXT_SETTING)
    G_reader_settings:saveSetting(MS.TXT_SETTING, nil)
    eq("TXT未配置不猜手机平板", MS.get_txt_profile(), nil)
    eq("TXT非法配置拒绝", MS.set_txt_profile("guess"), false)
    eq("TXT明确设置手机无缩进", MS.set_txt_profile("phone_plain"), true)
    eq("TXT配置读回", MS.get_txt_profile().block_size, 4096)
    local original_fetch, original_request, original_backup = MS.fetch_po, MS.request, MS.backup_po
    local WebDAV = require("inkbridge_webdav")
    local original_confirm = WebDAV.confirm_jump
    local path = (os.getenv("TEMP") or "/tmp") .. "/inkbridge-txt039-fixture.txt"
    local first = "第一段中文正文足够长用于读取校验。"
    local second = "第二段中文正文足够长用于写回校验。"
    local bytes = "\239\187\191" .. first .. "\r\n  " .. second
    local f = assert(io.open(path, "wb")); f:write(bytes); f:close()
    local total = Moon.utf8_len(first .. "\r\n  " .. second)
    local expected_hash = Moon.utf8_len(first .. "\n  ")
    local old_line = "123456*0@0#0:0.0%"
    MS.fetch_po = function() return old_line end
    local plugin = {server={type="webdav",address="https://dav",url="Books"},
        ui={document={file=path,getXPointer=function() return "/FictionBook/body/section/p/text().0" end,
            getTextFromXPointer=function() return second end}}, path=os.getenv("TEMP") or "/tmp"}
    local remote, confirm_opts
    WebDAV.confirm_jump = function(_, value, opts) remote, confirm_opts = value, opts end
    MS.import_from_moon(plugin, {already_confirmed=true})
    eq("TXT导入源锚点", remote and remote.text_anchor, first)
    eq("TXT导入强制唯一", remote and remote.require_unique_text, true)
    eq("TXT不重复确认", confirm_opts and confirm_opts.already_confirmed, true)
    local loc = MS.local_position(plugin)
    eq("TXT方向不解析DocFragment", loc and loc.section, 0)
    eq("TXT方向使用显示块内坐标", loc and loc.hash, expected_hash)
    local job, err = MS.build_push_job(plugin)
    check("TXT写回准备成功", job ~= nil, err)
    eq("TXT写回hash", job and job.hash, expected_hash)
    eq("TXT写回使用本机来源", job and Moon.parse(job.body).book_ref, MS.get_writer_ref(plugin))
    check("TXT不冒用原Moon设备", job and Moon.parse(job.body).book_ref ~= "123456")
    eq("TXT写回沿用at", job and Moon.parse(job.body).at, 0)
    eq("TXT写回单元", job and Moon.parse(job.body).star, 0)
    eq("TXT写回比例", job and Moon.parse(job.body).pct, tonumber(string.format("%.1f",expected_hash/total*100)))
    eq("TXT专属格式标记", job and job.format, "txt")
    eq("TXT文件名不碰EPUB", job and job.filename, "inkbridge-txt039-fixture.txt.po")
    eq("TXT原文自检不可省略", job and job.checked, "已通过（源 TXT 全文唯一）")
    local calls, backup_calls = {}, 0
    MS.backup_po = function(_, filename, value)
        backup_calls = backup_calls + 1
        eq("TXT备份准确文件名", filename, job.filename)
        eq("TXT备份逐字原值", value, old_line)
        return "backup.txt.po.bak"
    end
    MS.request = function(_, url, method, body)
        calls[#calls+1] = method
        eq("TXT绝不写其他书", url, job.url)
        if method == "PUT" then eq("TXT准确写入新记录", body, job.body); return 201 end
        return 200, "OK", #calls == 1 and old_line or job.body, nil, { etag = '"v1"' }
    end
    local ok = MS._do_push(plugin, job, {silent=true})
    eq("TXT回读成功", ok, true)
    eq("TXT先GET再PUT再GET", table.concat(calls,","), "GET,PUT,GET")
    eq("TXT备份仅一次", backup_calls, 1)
    local count = 0
    MS.request = function() count=count+1; return 200,"OK","changed" end
    eq("TXT远端变化拒绝", MS._do_push(plugin, job, {silent=true}), false)
    eq("TXT远端变化不PUT", count, 1)
    MS.request = function() error("provider exception") end
    eq("TXT预检抛异常不崩溃", MS._do_push(plugin, job, {silent=true}), false)
    local wrong = {}; for k,v in pairs(job) do wrong[k]=v end
    wrong.filename = "other.epub.po"
    count=0; MS.request=function() count=count+1 end
    eq("TXT错误文件名拒绝", MS._do_push(plugin, wrong, {silent=true}), false)
    eq("TXT错文件无网络操作", count, 0)
    wrong.filename=job.filename; wrong.url="https://dav/other.txt.po"
    eq("TXT错误URL拒绝", MS._do_push(plugin, wrong, {silent=true}), false)
    eq("TXT错URL无网络操作", count, 0)
    MS.request=function() count=count+1; return 200,"OK",old_line,nil,{etag='"v1"'} end
    MS.backup_po=function() return nil,"disk full" end
    count=0
    eq("TXT备份失败拒绝PUT", MS._do_push(plugin, job, {silent=true}), false)
    eq("TXT备份失败仅GET", count, 1)
    MS.backup_po=function() error("disk exception") end
    eq("TXT备份抛异常拒绝PUT", MS._do_push(plugin, job, {silent=true}), false)
    MS.backup_po=function() return "backup" end
    for _, mode in ipairs({"reject", "throw", "mismatch", "unreadable"}) do
        local n=0
        MS.request=function(_, _, method)
            n=n+1
            if n==1 then return 200,"OK",old_line,nil,{etag='"v1"'} end
            if method=="PUT" then
                if mode=="reject" then return 403,"Forbidden" end
                if mode=="throw" then error("PUT uncertain") end
                return 201
            end
            if mode=="unreadable" then return 500,"Error",job.body end
            return 200,"OK","wrong record"
        end
        eq("TXT失败不可报成功 "..mode, MS._do_push(plugin,job,{silent=true}), false)
    end
    MS.fetch_po=function() return nil,"network error" end
    eq("TXT取不到旧记录不创建", MS.build_push_job(plugin), nil)
    MS.fetch_po=function() return "123456*1@0#0:0%" end
    eq("TXT未知坐标旧记录不覆盖", MS.build_push_job(plugin), nil)
    MS.fetch_po=function() return old_line end
    plugin.ui.document.getTextFromXPointer=function() return "这是完全不同的另一本书的正文。" end
    eq("TXT异版原文不写回", MS.build_push_job(plugin), nil)
    local f2 = assert(io.open(path,"wb")); f2:write(first .. "\r\n轰——！\r\n" .. second); f2:close()
    local short_hash = Moon.utf8_len(first) + 1
    local short_total = Moon.utf8_len(first .. "\r\n轰——！\r\n" .. second)
    MS.fetch_po = function() return Moon.format("123456",0,short_hash,short_hash/short_total*100,0) end
    remote = nil
    MS.import_from_moon(plugin,{already_confirmed=true})
    eq("短段已确认自动提示仍须二次确认",remote,nil)
    local context_dialog = shown[#shown]
    eq("短段按钮明确前移",context_dialog.ok_text,"退到前段")
    check("短段明确不能精确定位",context_dialog.text:find("不能精确定位",1,true) ~= nil)
    context_dialog.ok_callback()
    eq("确认后只去紧邻前段",remote and remote.text_anchor,first)
    eq("前段仍要求全文唯一",remote and remote.require_unique_text,true)
    MS.fetch_po, MS.request, MS.backup_po = original_fetch, original_request, original_backup
    WebDAV.confirm_jump = original_confirm
    os.remove(path)
    G_reader_settings:saveSetting(MS.TXT_SETTING, old_profile)
end

print(string.format("\n合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
