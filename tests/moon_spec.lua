-- ============================================================================
-- tests/moon_spec.lua — InkBridge × 静读天下(Moon+ Reader)数据层回归测试
--
-- 覆盖：.po 行解析/生成、UTF-8 按字符处理、章内偏移换算、片段提取。
-- 示例使用合成写入端标识和书名，保留不同章节、偏移量和百分比格式。
-- 运行： luajit tests/moon_spec.lua   (在仓库根目录执行)
-- ============================================================================

local script_path = arg and arg[0] or "tests/moon_spec.lua"
local script_dir  = script_path:match("^(.*)[/\\][^/\\]*$") or "."
local PLUGIN_DIR  = script_dir .. "/../inkbridge.koplugin"

local Moon = dofile(PLUGIN_DIR .. "/inkbridge_moon.lua")

local passed, failed = 0, 0
local function check(label, cond, detail)
    if cond then passed = passed + 1; print("    PASS  " .. label)
    else failed = failed + 1
        print(string.format("    FAIL  %s%s", label, detail and ("  -> " .. tostring(detail)) or "")) end
end
local function eq(label, got, want)
    check(label, got == want, string.format("得到 %s，期望 %s", tostring(got), tostring(want)))
end

-- ── 解析：不同章节、偏移量与百分比格式 ────────────────────────────────────
print("== 解析进度示例 ==")
do
    local cases = {
        { "1234567890123*275@0#1722:22%",  275, 1722, 22    },
        { "1234567890123*546@0#1703:45%",  546, 1703, 45    },
        { "1234567890123*818@0#161:66.9%", 818, 161,  66.9  },
        { "1234567890123*7@0#1867:0%",     7,   1867, 0     },
        { "1234567890123*600@0#811:49.1%", 600, 811,  49.1  },
    }
    for _, c in ipairs(cases) do
        local p = Moon.parse(c[1])
        check("解析 " .. c[1], p ~= nil)
        if p then
            eq("  book_ref", p.book_ref, "1234567890123")
            eq("  star", p.star, c[2])
            eq("  hash", p.hash, c[3])
            eq("  pct", p.pct, c[4])
            eq("  at", p.at, 0)
        end
    end
    -- 末尾换行要能容忍(云端文件常带换行)
    local p = Moon.parse("1234567890123*275@0#1722:22%\n")
    check("容忍末尾换行", p ~= nil and p.hash == 1722)
end

-- ── 解析:坏输入必须报错而不是猜 ───────────────────────────────────────────
print("== 坏输入 ==")
do
    local bad = { "", "abc", "123", "123*456", "123*456@0", "123*456@0#789",
                  "123*456@0#789:", "123*456@0#789:abc", "1234567890123*275@0#1722" }
    for _, s in ipairs(bad) do
        local p, err = Moon.parse(s)
        check(string.format("拒绝 %q（%s）", s, tostring(err)), p == nil and err ~= nil)
    end
    check("非字符串也拒绝", select(1, Moon.parse(nil)) == nil)
end

-- ── 生成:格式与往返 ───────────────────────────────────────────────────────
print("== 生成 ==")
do
    eq("整数百分比不补小数", Moon.format("1234567890123", 600, 811, 49.1), "1234567890123*600@0#811:49.1%")
    eq("整数百分比写法",     Moon.format("1234567890123", 275, 1722, 22),  "1234567890123*275@0#1722:22%")
    eq("一位小数保留",       Moon.format("1234567890123", 818, 161, 66.9), "1234567890123*818@0#161:66.9%")
    eq("at 可指定",          Moon.format("1234567890123", 7, 1867, 0, 1),  "1234567890123*7@1#1867:0%")
    for _, s in ipairs({ "1234567890123*275@0#1722:22%", "1234567890123*818@0#161:66.9%" }) do
        local p = Moon.parse(s)
        eq("往返一致 " .. s, Moon.format(p.book_ref, p.star, p.hash, p.pct, p.at), s)
    end
end

-- ── UTF-8 按字符 ──────────────────────────────────────────────────────────
print("== UTF-8 ==")
do
    eq("纯中文长度", Moon.utf8_len("龙王"), 2)
    eq("纯英文长度", Moon.utf8_len("abc"), 3)
    eq("混合长度",   Moon.utf8_len("a龙b"), 3)
    eq("空串长度",   Moon.utf8_len(""), 0)
    eq("取中间两字", Moon.utf8_sub("龙王给出个说法", 3, 2), "给出")
    eq("取首字",     Moon.utf8_sub("龙王给出个说法", 1, 1), "龙")
    eq("取到末尾",   Moon.utf8_sub("龙王给出个说法", 6, 99), "说法")
    eq("取最后一个字", Moon.utf8_sub("龙王给出个说法", 7, 99), "法")
    eq("该串共 7 字", Moon.utf8_len("龙王给出个说法"), 7)
    eq("start 越界", Moon.utf8_sub("龙王", 5, 2), "")
end

-- ── 章内偏移换算(与静读天下口径一致:全部正文按顺序累加) ────────────────
print("== 章内偏移 ==")
do
    local paras = {
        "第一段：这一段的长度是固定的，用来占位。",           -- 20 字
        "第二段：龙王给出个说法，如果真有冒充者，请龙王指出来。", -- 27 字
        "第三段：最后一段。",                                 -- 9 字
    }
    eq("段内偏移累计", Moon.utf8_len(paras[1]), 20)
    eq("第1段起点", Moon.offset_of(paras, 1, 0), 0)
    eq("第2段起点", Moon.offset_of(paras, 2, 0), 20)
    eq("第2段内 4 字处", Moon.offset_of(paras, 2, 4), 24)
    eq("第3段起点", Moon.offset_of(paras, 3, 0), 47)

    local i, o = Moon.locate(paras, 24)
    eq("反查段号", i, 2); eq("反查段内偏移", o, 4)
    local i2, o2 = Moon.locate(paras, 0)
    eq("反查首段", i2, 1); eq("反查首段偏移", o2, 0)
    local i3, o3 = Moon.locate(paras, 20)
    eq("边界落在下一段首", i3, 2); eq("边界偏移 0", o3, 0)
    local i4, o4 = Moon.locate(paras, 9999)
    eq("越界落最后一段", i4, 3); eq("越界偏移为段长", o4, 9)
end

-- ── 片段提取(用于 KOReader 全文搜索定位) ────────────────────────────────
print("== 片段提取 ==")
do
    local text = "第二段：龙王给出个说法，如果真有冒充者，请龙王指出来。"
    eq("偏移处片段(8 字含标点)", Moon.snippet(text, 4, 8), "龙王给出个说法，")
    eq("偏移处片段(7 字)",       Moon.snippet(text, 4, 7), "龙王给出个说法")
    eq("整段长度",   Moon.utf8_len(text), 27)
    eq("偏移等于全长要拒绝", Moon.snippet(text, 27, 10), nil)
    eq("偏移越界要拒绝",     Moon.snippet(text, 99, 10), nil)
    eq("末尾自动截断",       Moon.snippet(text, 25, 10), "来。")
    eq("长度 0 要拒绝",      Moon.snippet(text, 3, 0), nil)
end

-- ── 与静读天下对接的路径与文本工具 ──────────────────────────────────────
print("== 路径与文本工具 ==")
do
    -- HTML → 纯文本(偏移口径的关键:必须去掉所有空白)
    eq("去标签", Moon.plain_text("<p>龙王</p>"), "龙王")
    eq("去空白与换行", Moon.plain_text("<p>龙王\n  给出 </p>"), "龙王给出")
    eq("实体解码", Moon.plain_text("a&amp;b&lt;c&gt;d&quot;e&apos;f"), "a&b<c>d\"e'f")
    eq("nbsp 直接丢", Moon.plain_text("龙王&nbsp;给出"), "龙王给出")
    eq("十进制实体", Moon.plain_text("a&#65;b"), "aAb")
    eq("非 ASCII 数字实体忽略", Moon.plain_text("a&#20320;b"), "ab")

    -- 目录规范化
    eq("默认值兜底", Moon.normalize_dir(nil, "Apps/Books/.Moon+/Cache"), "Apps/Books/.Moon+/Cache")
    eq("去首尾空白", Moon.normalize_dir("  Apps/x/  ", "d"), "Apps/x")
    eq("反斜杠归一", Moon.normalize_dir("Apps\\x", "d"), "Apps/x")
    eq("保留开头斜杠(绝对路径)", Moon.normalize_dir("/dav/1/BOOK", "d"), "/dav/1/BOOK")
    eq("空串退回默认", Moon.normalize_dir("   ", "def"), "def")

    -- 文件名
    eq("取书名", Moon.po_filename("/books/示例书 (冰临神下) (Z-Library).epub"),
       "示例书 (冰临神下) (Z-Library).epub.po")
    eq("Windows 路径", Moon.po_filename("D:\\b\\书名.epub"), "书名.epub.po")
    eq("空路径返回 nil", Moon.po_filename(""), nil)

    -- URL 拼装
    eq("相对目录接在 WebDAV 目标之后",
       Moon.build_url("https://dav.example.com/dav", "/1/BOOK/inkbridge/test",
                      "Apps/Books/.Moon+/Cache", "a b.epub.po"),
       "https://dav.example.com/dav/1/BOOK/inkbridge/test/Apps/Books/.Moon+/Cache/a%20b.epub.po")
    eq("绝对目录从服务器根算起(忽略 WebDAV 目标)",
       Moon.build_url("https://dav.example.com/dav", "/1/BOOK/inkbridge/test",
                      "/Apps/Books/.Moon+/Cache", "x.po"),
       "https://dav.example.com/dav/Apps/Books/.Moon+/Cache/x.po")
    eq("地址尾部斜杠容错",
       Moon.build_url("https://dav.example.com/dav/", "", "Apps", "x.po"),
       "https://dav.example.com/dav/Apps/x.po")
    eq("中文按 UTF-8 字节转义",
       Moon.build_url("https://d/", "", "Apps", "示例书.epub.po"),
       "https://d/Apps/%E7%A4%BA%E4%BE%8B%E4%B9%A6.epub.po")
end

-- ── 章节文件扩展名判定 ────────────────────────────────────────────────────
-- 曾经的 bug:过滤写成 %.html?$,匹配不了 .xhtml,章节表被筛空,
-- 于是任何一本用 .xhtml 的书都会报「章节序号超出本书范围」。
print("== 章节文件扩展名 ==")
do
    check("xhtml 要认", Moon.is_html_href("OEBPS/Text/chapter1_35.xhtml"))
    check("html 要认",  Moon.is_html_href("a.html"))
    check("htm 要认",   Moon.is_html_href("a.htm"))
    check("大写要认",   Moon.is_html_href("A.XHTML"))
    check("css 不认",   not Moon.is_html_href("Styles/style.css"))
    check("opf 不认",   not Moon.is_html_href("OEBPS/content.opf"))
    check("无扩展名不认", not Moon.is_html_href("README"))
    check("非字符串不认", not Moon.is_html_href(nil))
end

-- ── 章节拆块与"可搜索片段" ───────────────────────────────────────────────
-- 针对一个真实踩过的坑:片段跨段 → 全文搜索搜不到 → 掉进百分比兜底、落点差很远。
print("== 章节拆块与可搜索片段 ==")
do
    local html = '<body><div><div class="logo"><img src="x.png"/></div>'
        .. '<h2>第595章 比气</h2><p>第一段文字。</p>'
        .. '<p>第二段：龙王给出个说法，如果真有冒充者。</p></div></body>'
    local bl = Moon.blocks_from_html(html)
    eq("块数(空 logo 不计入)", #bl, 3)
    eq("第一块是标题", bl[1], "第595章比气")
    eq("第二块", bl[2], "第一段文字。")
    eq("第三块", bl[3], "第二段：龙王给出个说法，如果真有冒充者。")
    eq("各块拼接 == plain_text(整章)", table.concat(bl), Moon.plain_text(html))

    -- 片段必须落在单块内:从第三块内"龙王"处取
    local off_p3 = Moon.utf8_len(bl[1]) + Moon.utf8_len(bl[2])
    local s = Moon.snippet_in_blocks(bl, off_p3 + 4, 6)
    eq("片段取自块内", s, "龙王给出个说")
    check("片段是该块的子串", s ~= nil and bl[3]:find(s, 1, true) ~= nil)

    -- 离块尾太近要往前借,借完仍是该块子串
    local long = "这是一段足够长的文字用来测试向前借用"
    local blocks = { "标题", long }
    local near_end = Moon.utf8_len(blocks[1]) + Moon.utf8_len(long) - 2
    local s2 = Moon.snippet_in_blocks(blocks, near_end, 20)
    check("借字后够长", s2 ~= nil and Moon.utf8_len(s2) >= 6)
    check("借字后仍在同一块内", s2 ~= nil and long:find(s2, 1, true) ~= nil)

    -- 越界要拒绝,而不是给出跨块片段
    eq("偏移超过全长要拒绝", Moon.snippet_in_blocks(blocks, 9999, 20), nil)
    eq("空块列表要拒绝", Moon.snippet_in_blocks({}, 0, 20), nil)

    -- 书籍卷名可能是短块,紧接着才是章节标题;章首坐标应顺延取同章可搜索锚点。
    local short_lead = { "旅行家", "第二百五十章终点", "正文内容足够长用于定位" }
    eq("章首短卷名顺延到章节标题", Moon.snippet_in_blocks(short_lead, 0, 20),
       "第二百五十章终点")
    eq("短块内部偏移不足时仍拒绝猜测", Moon.snippet_in_blocks(short_lead, 1, 20), nil)
    eq("短卷名兜底跳过跨行标题选正文", Moon.snippet_in_blocks(short_lead, 0, 20,
       { "div", "h2", "p" }), "正文内容足够长用于定位")
    eq("同章仅短卷名和标题时不越章找正文", Moon.snippet_in_blocks(
       { "旅行家", "第三部总 结" }, 0, 20, { "div", "h2" }), nil)
end

print("== Moon+ 10.7 中文 EPUB 显示偏移与正文坐标 ==")
do
    local function layout(s) return Moon.blocks_tagged_from_html("<body>" .. s .. "</body>", true).layout end
    local function offsets(map, p, off, text)
        return Moon.display_offsets(map, { p_index = p, text_offset = off }, text)
    end
    -- 复现雷电第二章第 4 页：标题紧凑 7 字，正文每段 114 字。
    local chapter = '<h1>第二章 湖畔手记</h1>' .. string.rep('<p>' .. string.rep('水', 114) .. '</p>', 8)
        .. '<p>' .. string.rep('河',102) .. '清诗暮流千高红流空晓桃。</p>'
    local map = layout(chapter)
    local compact, b, off = Moon.display_position(map,1040)
    eq("越过标题空格和九处分隔", compact, 1021)
    eq("还原第九段", b.p, 9)
    eq("还原第九段第103字", off, 102)
    eq("段尾可用原文", Moon.utf8_sub(b.value, off + 1, 12), "清诗暮流千高红流空晓桃。")
    local c, wire = offsets(map, 9, 102, b.value)
    eq("反向不把分隔算入全书正文", c, 1021)
    eq("屏首回写不漂移", wire, 1040)
    eq("最后一个显示字符可超过紧凑长度", Moon.display_position(map,1051), 1032)
    eq("不把章尾哨兵当正文", Moon.display_position(map,1052), nil)
    eq("负坐标不能按章首处理", Moon.display_position(map,-1), nil)
    eq("小数不能按空行处理", Moon.display_position(map,8.5), nil)
    eq("整书统计不附加显示表", Moon.blocks_tagged_from_html(chapter).layout, nil)
    eq("纯西文沿用原坐标", layout('<p>one</p><p>two</p>'), nil)
    eq("未知正文块沿用原坐标", layout('<li>甲乙</li><p>丙丁</p>'), nil)
    eq("不猜正文内部换行模式", layout('<p>甲<br/>乙</p>'), nil)
    local para = '第001段，山川草木，远近高低。千里之行，始于足下。'
    local function sample(css, heading)
        heading = heading or 'h3'
        local html = '<body><'..heading..'>第一章湖畔校验</'..heading..'>'
            .. string.rep('<p class="a copy">'..para..'</p>', 13)..'</body>'
        return Moon.blocks_tagged_from_html(html, true, css).layout
    end
    for _,rule in ipairs({'.copy { margin-top: 0; }', 'p.copy{margin-bottom:1em}', 'p {margin-top:0;margin-bottom:1em}',
            '.copy{margin:0 0 1em}', 'p{margin-left:1em}', 'h3, .copy{margin:0}'}) do
        local styled = sample(rule)
        local compact13, p13, off13 = Moon.display_position(styled,332)
        eq("有段距时雷电第 13 段",p13.p,13)
        eq("CSS 只改变显示位置",compact13,319)
        eq("雷电第 13 段首字",off13,0)
        eq("段内反向换算",select(2,offsets(styled,13,4,para)),336)
    end
    for _,rule in ipairs({'p{text-indent:2em}', '.other{margin-top:0}', '/*p{margin-bottom:1em}*/', 'h3{margin-top:0}', '.parent p{margin-top:0}',
            '@media print {h3{color:red}p{margin:0}}', '/*p{margin:0}', string.rep(' ',65530)..'{x}'}) do
        eq("默认段距或无关样式不影响 h3 正文",select(2,offsets(sample(rule),12,0,para)),317)
    end
    eq("对照书 h1 默认样式",select(2,offsets(sample(nil,'h1'),11,0,para)),289)
    local h3 = Moon.parse_xpointer('/body/DocFragment[11]/body/h3/text().0')
    eq("h3 章首写回零",Moon.display_offsets(sample(),h3,'第一章湖畔校验'),0)
    eq("h3 仍校验标题全文",Moon.display_offsets(sample(),h3,'第一章另一本书'),nil)
    eq("行内声明也看前一段",layout('<p>甲</p><p style="margin-top:0">乙</p><p>丙</p>')[3].first,6)
    local function mixed(styled)
        local parts = {'<h3>第一章湖畔校验</h3>'}
        for n=1,16 do
            parts[#parts+1]=(styled(n) and '<p style="margin-top:0">' or '<p>')..para..'</p>'
        end
        return layout(table.concat(parts))
    end
    eq('仅首段有边距',mixed(function(n) return n==1 end)[13].first,316)
    eq('只有首段无边距',mixed(function(n) return n~=1 end)[14].first,334)
    eq('中间一段无边距影响两侧',mixed(function(n) return n~=5 end)[14].first,334)
    eq('孤立的边距声明',mixed(function(n) return n==5 end)[13].first,317)
    eq('每三段中两段相邻有边距',mixed(function(n) return n%3~=0 end)[13].first,312)
    eq('偶数段有边距',mixed(function(n) return n%2==0 end)[12].first,289)
    local alt=mixed(function(n) return n%2==1 end)
    local _, picked, at = Moon.display_position(alt,287)
    check('奇数段有边距，屏首空行归到第十一段',picked.p==11 and at==0 and picked.first==288)
    local _, typed, offset = Moon.display_position(mixed(function() return true end),426)
    check('零边距第十六段在行中',typed.p==16 and offset==13)
    local logo = '<div><img src="logo.png"/></div>'
    local title = '<h2>第四章 湖畔手记</h2>'
    local start = Moon.parse_xpointer('/body/DocFragment[1]/body/h2/text().0')
    local function header(s, label)
        local m = layout(s .. '<p>段落</p>')
        return Moon.display_offsets(m, start, label or '第四章 湖畔手记')
    end
    eq("可核对的直接 h2 章首写回零", header(title), 0)
    eq("章图后的标题不算起点", header(logo .. title), nil)
    eq("正文后的标题不算起点", header('<p>正文</p>' .. title), nil)
    eq("嵌套标题不写章首", header('<div>' .. title .. '</div>'), nil)
    eq("短标题不写章首", header('<h2>前言</h2>', '前言'), nil)
    eq("换行标题不写章首", header('<h2>第四章<br/>湖畔手记</h2>'), nil)
    eq("行内标签不写章首", header('<h2><span>第四章 湖畔手记</span></h2>'), nil)
    local h = layout(logo .. '<h2>章名<br />\n  <b>副题</b></h2>\n<p>段落</p>')
    eq("独立章图、换行标题、粗体与分隔", h[2].first, 9)
    check("保留换行标题标记，不能拼成连续搜索词", h[1].multiline and not h[2].multiline)
    local solo = Moon.parse_xpointer("/body/DocFragment[3]/body/p/text().1")
    local _, solo_hash = Moon.display_offsets(h, solo, "段落")
    eq("全章唯一段落可省略下标", solo_hash, 10)
    local _, _, _, _, head = offsets(h, 1, 0, "段落")
    eq("跨行标题的首段与章首对应", head, 0)
    local _, _, _, _, literal = offsets(layout('<h2>第二章 湖畔手记</h2><p>段落</p>'), 1, 0, "段落")
    eq("可独立搜索的长标题不能用首段代替", literal, nil)
    eq("省略下标仍核对节点全文", Moon.display_offsets(h, solo, "另一段"), nil)
    eq("不同容器下的单段不能冒充全章第一段", Moon.display_offsets(layout('<div><p>段落</p></div><div><p>段落</p></div>'), solo, "段落"), nil)
    local grouped = layout('<div><p>段落</p></div><div><p>段落</p></div>')
    local second = Moon.parse_xpointer('/body/DocFragment[1]/body/div[2]/p/text().1')
    local _, second_hash = Moon.display_offsets(grouped, second, '段落')
    eq("分区内唯一的 p 可省略下标，按路径区分相同段落", second_hash, 5)
    eq("省略下标不能忽略同级空段", Moon.display_offsets(layout('<p>段落</p><p></p>'), solo, '段落'), nil)
    eq("省略下标不能忽略同级隐藏段", Moon.display_offsets(layout('<p>段落</p><p style="display:none">隐藏</p>'), solo, '段落'), nil)
    eq("仅一段时仍拒绝分区不符", Moon.display_offsets(layout('<div><p>段落</p></div>'), solo, '段落'), nil)
    eq("sup 下标不能冒充段号", Moon.parse_xpointer('/body/DocFragment[1]/body/p[3]/sup[2]/text().0').p_index, 3)
    local repeated = layout('<div><p>第一处段落。</p><p>重复的文字内容。</p></div>'
        .. '<div><p>第二处段落。</p><p>重复的文字内容。</p></div>')
    local function in_group(group, p, value)
        local xp = '/body/DocFragment[1]/body/' .. group .. 'p[' .. p .. ']/text().0'
        return Moon.display_offsets(repeated, Moon.parse_xpointer(xp), value)
    end
    local _, first_copy = in_group('div[1]/', 2, '重复的文字内容。')
    local _, second_copy = in_group('div[2]/', 2, '重复的文字内容。')
    eq("第一个分区的重复段", first_copy, 8)
    eq("第二个分区从头计段号，显示偏移继续累计", second_copy, 26)
    eq("分区和段号吻合但原文不符仍拒绝", in_group('div[2]/', 1, '第一处段落。'), nil)
    eq("分区无法对应不按相同段号覆盖", in_group('div[3]/', 2, '重复的文字内容。'), nil)
    eq("多分区的缩写路径不能猜", offsets(repeated,2,0,'重复的文字内容。'), nil)
    local quoted = Moon.parse_xpointer('/body/DocFragment[3]/body/div/blockquote[2]/p[2]/text().1')
    eq("单个容器归一化，同级下标保留", quoted.parent_path, 'div[1]/blockquote[2]/')
    local hidden = layout('<h2 style="display: none">隐藏</h2>' .. logo .. '<p>书名</p><p>正文</p>')
    eq("隐藏标题不占显示坐标", hidden[1].first, 3)
    eq("紧凑坐标仍与全书统计一致", Moon.display_position(hidden,7), 4)
    local g = layout('<div><p>　　甲𠀀乙 丙</p>\n<p><br/></p><p>尾段</p></div>')
    eq("单个扩展汉字占两个显示单元", g[1].limit, 6)
    eq("不允许切开代理对", Moon.display_position(g,2), nil)
    eq("原始文本保留全角缩进", Moon.display_position(g,3), 4)
    eq("空行归到后续第一个可见字", Moon.display_position(g,8), 6)
    eq("空行保留 DOM 段序", g[2].p, 3)
    local c2, w2 = offsets(g, 1, 6, '　　甲𠀀乙 丙')
    eq("段内空格不增加紧凑坐标", c2, 5)
    eq("段内空格增加显示坐标", w2, 5)
    eq("段落不一致拒绝写回", offsets(g, 1, 1, '甲𠀀乙 丙'), nil)
    eq("段内越界拒绝写回", offsets(g, 1, 7), nil)
    local snippet, skip = Moon.snippet_in_blocks({ '前面是足够长的文字。' }, 8, 48)
    eq("段尾借字保留对应的偏移", skip, 4)
    eq("借字后仍能还原真实起点", Moon.utf8_sub(snippet, skip + 1, 2), '字。')
end

-- ── 反向:xpointer → (章节序号, 段序, 段内偏移) ───────────────────────────
print("== xpointer 解析(写回方向) ==")
do
    local p = Moon.parse_xpointer("/body/DocFragment[1147]/body/p[8]/text().30")
    check("完整路径可解析", p ~= nil)
    if p then
        eq("  section = DocFragment - 1", p.section, 1146)
        eq("  p_index", p.p_index, 8)
        eq("  text_offset", p.text_offset, 30)
    end

    local q = Moon.parse_xpointer("DocFragment[1] p[1] text().0")
    check("缩写形可解析", q ~= nil)
    if q then
        eq("  缩写形 section", q.section, 0)
        eq("  缩写形 p_index", q.p_index, 1)
        eq("  缩写形 text_offset", q.text_offset, 0)
    end

    -- 嵌套路径要取**最后一个** p[N](最靠近 text() 的那个才是目标)
    local r = Moon.parse_xpointer("/body/DocFragment[5]/body/div[2]/p[3]/p[9]/text().7")
    check("嵌套路径可解析", r ~= nil and r.p_index == 9, r and r.p_index)

    -- 没有 text() → 视为该段开头
    local s = Moon.parse_xpointer("/body/DocFragment[5]/body/p[2]")
    check("没有 text() 也能解析", s ~= nil)
    if s then
        eq("  text_offset 记 0", s.text_offset, 0)
        eq("  p_index 仍在", s.p_index, 2)
    end

    -- 停在标题上:没有 p[]
    local u = Moon.parse_xpointer("/body/DocFragment[5]/body/h2/text().3")
    check("标题位置可解析", u ~= nil and u.p_index == 0)

    eq("空串要拒绝", Moon.parse_xpointer(""), nil)
    eq("nil 要拒绝", Moon.parse_xpointer(nil), nil)
    eq("没有 DocFragment 要拒绝", Moon.parse_xpointer("/body/div/p[1]/text().0"), nil)
    eq("空串不能靠 p[] 蒙混过关", Moon.parse_xpointer("p[3]/text().1"), nil)
end

-- ── 反向:(第几个 <p>, 段内偏移) → 章内偏移 ───────────────────────────────
print("== 反向换算:(第几个 <p>, 段内偏移) → 章内偏移 ==")
do
    -- 章标题计入字符偏移，但不计入 <p> 的序号。
    local tagged = {
        { tag = "h1", text = "第一章" },        -- 3 字,不计入 <p>
        { tag = "p",  text = "一二三四五" },    -- 5 字,第 1 个 <p>
        { tag = "p",  text = "六七八九十" },    -- 5 字,第 2 个 <p>
    }
    eq("第 1 个 <p> 段内 0 → 3",  Moon.offset_from_tagged(tagged, 1, 0), 3)
    eq("第 1 个 <p> 段内 2 → 5",  Moon.offset_from_tagged(tagged, 1, 2), 5)
    eq("第 2 个 <p> 段内 0 → 8",  Moon.offset_from_tagged(tagged, 2, 0), 8)
    eq("第 2 个 <p> 段尾 5 → 13", Moon.offset_from_tagged(tagged, 2, 5), 13)
    eq("段内偏移越界要拒绝",     Moon.offset_from_tagged(tagged, 2, 6), nil)
    eq("p_index 超出本章要拒绝", Moon.offset_from_tagged(tagged, 9, 0), nil)
    eq("p_index = 0 要拒绝",     Moon.offset_from_tagged(tagged, 0, 0), nil)
    eq("空块表要拒绝",           Moon.offset_from_tagged({}, 1, 0), nil)
    eq("非表要拒绝",             Moon.offset_from_tagged(nil, 1, 0), nil)

    -- 非 <p> 的块(标题/div)也必须计入偏移 —— 否则整章会错位
    local with_div = {
        { tag = "div", text = "前置内容" },     -- 4 字
        { tag = "p",   text = "甲乙丙" },       -- 3 字,第 1 个 <p>
    }
    eq("前面的 div 计入累计", Moon.offset_from_tagged(with_div, 1, 0), 4)
end

-- ── 分块:保留标签 ─────────────────────────────────────────────────────────
print("== 分块(保留标签,写回要数第几个 <p>) ==")
do
    local html = '<body><div><div class="logo"><img src="x.png"/></div>'
        .. '<h2>第595章比气</h2><p>第一段文字。</p>'
        .. '<p>第二段：龙王给出个说法，如果真有冒充者。</p></div></body>'
    local t = Moon.blocks_tagged_from_html(html)
    eq("块数", #t, 3)
    eq("第 1 块标签", t[1].tag, "h2")
    eq("第 2 块标签", t[2].tag, "p")
    eq("第 3 块标签", t[3].tag, "p")
    eq("第 1 块文本", t[1].text, "第595章比气")
    -- 两个版本必须逐字一致,否则读写两个方向会错位
    eq("带标签版与纯文本版一致",
       table.concat({ t[1].text, t[2].text, t[3].text }),
       table.concat(Moon.blocks_from_html(html)))
end

-- ── 写回整行 ───────────────────────────────────────────────────────────────
print("== 生成整行(写回静读天下) ==")
do
    local line = Moon.format("1234567890123", 1146, 458, 93.8032, 0)
    eq("生成的内容", line, "1234567890123*1146@0#458:93.8%")
    local back = Moon.parse(line)
    check("生成的内容能被自己解析回来", back ~= nil)
    if back then
        eq("  回读 book_ref", back.book_ref, "1234567890123")
        eq("  回读 star", back.star, 1146)
        eq("  回读 hash", back.hash, 458)
    end
    eq("整数百分比不留小数位", Moon.format("1", 2, 3, 94, 0), "1*2@0#3:94%")
    eq("@ 字段必须原样透传", Moon.format("1", 2, 3, 50, 7), "1*2@7#3:50%")

    -- 读写闭环：两个偏移量来回一趟必须不变。
    for _, case in ipairs({ { 1146, 458 }, { 1144, 2821 }, { 600, 811 } }) do
        local l = Moon.format("1234567890123", case[1], case[2], 50, 0)
        local r = Moon.parse(l)
        check(string.format("闭环 *%d #%d", case[1], case[2]),
              r ~= nil and r.star == case[1] and r.hash == case[2])
    end

    eq("compact 去掉所有空白", Moon.compact(" 甲\n乙\t丙 "), "甲乙丙")
    eq("compact 容忍 nil", Moon.compact(nil), "")
end

do
    local html = '<body><DIV>前言<div><h2>标题</h2><p>甲乙<span>丙丁</span></p>'
        .. '<div><p>戊己庚辛</p></div>尾注</div>后记</DIV></body>'
    local blocks = Moon.blocks_tagged_from_html(html)
    eq("嵌套容器保留全部六块", #blocks, 6)
    eq("容器直接正文仍计数", blocks[1] and blocks[1].text, "前言")
    eq("嵌套标题保留标签", blocks[2] and blocks[2].tag, "h2")
    eq("内层段落不被div吞掉", blocks[3] and blocks[3].tag, "p")
    eq("行内标签不拆段", blocks[3] and blocks[3].text, "甲乙丙丁")
    eq("首段累计标题和前言", Moon.offset_from_tagged(blocks, 1, 0), 4)
    eq("第二段累计不重算容器", Moon.offset_from_tagged(blocks, 2, 1), 9)
    eq("嵌套容器文字总数不重复", Moon.utf8_len(table.concat(Moon.blocks_from_html(html))), 16)
    local mixed = Moon.blocks_tagged_from_html('<div><!-- <p>假段</p> --><script>a < b</script>'
        .. '<style>x > p {}</STYLE  ><P>真<span>正</span>段</P></div>')
    eq("注释脚本样式不当正文", #mixed, 1)
    eq("大写段落标签可识别", mixed[1] and mixed[1].tag, "p")
    eq("保留实际正文", mixed[1] and mixed[1].text, "真正段")
    local unclosed = Moon.blocks_tagged_from_html('<div><p>未闭合正文')
    eq("未闭合容器仍保留段落", unclosed[1] and unclosed[1].tag, "p")
    local selfclosed = Moon.blocks_tagged_from_html('<div><script/><style /><p>正文</p></div>')
    eq("自闭合脚本样式不吞后文", selfclosed[1] and selfclosed[1].text, "正文")
    eq("异常深度拒绝猜坐标", #Moon.blocks_tagged_from_html(string.rep("<div>", 300) .. "<p>正文</p>"), 0)
    local body_text = Moon.blocks_tagged_from_html("<body>前言<div>中段</div>尾注</body>")
    eq("body直写正文完整保留", table.concat((function()
        local texts = {}; for i, b in ipairs(body_text) do texts[i] = b.text end; return texts
    end)()), "前言中段尾注")
end

print(string.format("\n合计：%d 通过，%d 失败", passed, failed))
os.exit(failed == 0 and 0 or 1)
